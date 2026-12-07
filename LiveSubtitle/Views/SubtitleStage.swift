import SwiftUI

/// 字幕滚动区域。
/// - 确定结果：白色，越早的行越暗（可在设置中关闭）。
/// - 临时结果：半透明白色，紧跟在最后，随识别不断刷新。
/// - 区分说话人：识别出两个以上的人时，在换人的那一句上方显示彩色的「说话人 A / B」。
/// - 自动滚到底；用户手动往上翻时暂停跟随，并出现「回到最新」。
struct SubtitleStage: View {
    let segments: [TranscriptSegment]
    let volatileText: String
    var speakerProfiles: [SpeakerProfile] = []
    let fontSize: Double
    let alignment: SubtitleAlignment
    let fadeHistory: Bool
    let topInset: CGFloat
    let bottomInset: CGFloat

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var followsLatest = true

    var body: some View {
        let speakers = SpeakerDirectory(segments: segments, profiles: speakerProfiles)
        ScrollView {
            VStack(alignment: alignment.horizontal, spacing: fontSize * 0.42) {
                ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                    VStack(alignment: alignment.horizontal, spacing: fontSize * 0.14) {
                        if let slot = speakerChange(at: index, in: speakers) {
                            SpeakerTag(
                                slot: slot,
                                name: speakers.name(for: segment.speaker),
                                recognized: speakers.isRecognized(segment.speaker),
                                size: max(15, fontSize * 0.36)
                            )
                                .opacity(max(opacity(forLineAt: index), 0.6))
                                .padding(.top, index == 0 ? 0 : fontSize * 0.2)
                                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .leading)))
                        }
                        line(segment.text)
                            .foregroundStyle(.white.opacity(opacity(forLineAt: index)))
                    }
                    .frame(maxWidth: .infinity, alignment: alignment.frame)
                    .animation(.smooth(duration: 0.3), value: speakerChange(at: index, in: speakers))
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 12)),
                        removal: .opacity
                    ))
                }

                if !volatileText.isEmpty {
                    line(volatileText)
                        .foregroundStyle(.white.opacity(0.5))
                        .contentTransition(.opacity)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: alignment.frame)
            .padding(.horizontal, 28)
            .animation(.smooth(duration: 0.35), value: segments.count)
        }
        .contentMargins(.top, topInset, for: .scrollContent)
        .contentMargins(.bottom, bottomInset, for: .scrollContent)
        .scrollIndicators(.hidden)
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.visibleRect.maxY >= geometry.contentSize.height - 80
        } action: { _, nearBottom in
            followsLatest = nearBottom
        }
        .onChange(of: segments) { scrollToLatest() }
        .onChange(of: volatileText) { scrollToLatest() }
        .onChange(of: fontSize) { scrollToLatest(force: true) }
        .mask {
            // 顶部渐隐：旧字幕像“滚出画面”一样慢慢消失
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.22),
                    .init(color: .black, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
        .overlay(alignment: .bottom) {
            if !followsLatest {
                Button {
                    scrollToLatest(force: true)
                } label: {
                    Label("回到最新", systemImage: "arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .glassEffect(.regular.interactive(), in: .capsule)
                .padding(.bottom, bottomInset - 56)
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .animation(.smooth(duration: 0.25), value: followsLatest)
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(.system(size: fontSize, weight: .bold))
            .lineSpacing(fontSize * 0.12)
            .multilineTextAlignment(alignment.text)
            .frame(maxWidth: .infinity, alignment: alignment.frame)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 这一句换了说话人时返回新说话人的显示序号；同一个人连续说就不重复标注。
    private func speakerChange(at index: Int, in speakers: SpeakerDirectory) -> Int? {
        guard speakers.isMultiSpeaker, let slot = speakers.slot(for: segments[index].speaker) else { return nil }
        if index > 0, speakers.slot(for: segments[index - 1].speaker) == slot { return nil }
        return slot
    }

    private func opacity(forLineAt index: Int) -> Double {
        guard fadeHistory else { return 1 }
        // 有临时结果时，最后一条确定结果也算“上一行”
        let distance = segments.count - 1 - index + (volatileText.isEmpty ? 0 : 1)
        switch distance {
        case 0: return 1
        case 1: return 0.78
        case 2: return 0.58
        default: return 0.42
        }
    }

    private func scrollToLatest(force: Bool = false) {
        guard force || followsLatest else { return }
        withAnimation(.smooth(duration: 0.3)) {
            position.scrollTo(edge: .bottom)
        }
    }
}
