import SwiftUI

/// 说话人的配色：黑底上都够亮、彼此好区分。
enum SpeakerPalette {
    static let colors: [Color] = [
        Color(red: 0.39, green: 0.78, blue: 1.00), // 天蓝
        Color(red: 1.00, green: 0.62, blue: 0.30), // 橙
        Color(red: 0.42, green: 0.90, blue: 0.56), // 薄荷绿
        Color(red: 1.00, green: 0.45, blue: 0.62), // 粉
        Color(red: 1.00, green: 0.86, blue: 0.35), // 黄
        Color(red: 0.72, green: 0.58, blue: 1.00), // 紫
        Color(red: 0.35, green: 0.88, blue: 0.86), // 青
        Color(red: 0.96, green: 0.55, blue: 0.95), // 洋红
    ]

    static func color(for slot: Int) -> Color {
        colors[slot % colors.count]
    }
}

/// 字幕上方的说话人标签：彩色圆点 + 「说话人 A」。
struct SpeakerTag: View {
    let slot: Int
    var name: String?
    /// 声纹库里认出的人：名字后面加一个小勾
    var recognized = false
    var size: Double = 17

    private var badge: String {
        name?.first.map(String.init) ?? SpeakerDirectory.letter(at: slot)
    }

    private var title: String { name ?? "说话人 \(SpeakerDirectory.letter(at: slot))" }

    var body: some View {
        let color = SpeakerPalette.color(for: slot)
        HStack(spacing: size * 0.4) {
            Text(badge)
                .font(.system(size: size * 0.78, weight: .heavy, design: .rounded))
                .foregroundStyle(.black)
                .frame(width: size * 1.3, height: size * 1.3)
                .background(color, in: .circle)
            Text(title)
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .foregroundStyle(color)
                .lineLimit(1)
            if recognized {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: size * 0.8))
                    .foregroundStyle(color.opacity(0.8))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(recognized ? "\(title)，声纹已认出" : title)
    }
}
