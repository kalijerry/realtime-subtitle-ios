import SwiftData
import SwiftUI

/// 全屏黑底字幕主界面。
/// 轻点屏幕可以隐藏 / 显示控件，只留下字幕本身。
struct ContentView: View {
    @Environment(\.modelContext) private var context
    @State private var transcriber = LiveTranscriber()
    @Query private var voiceprints: [Voiceprint]
    @State private var chromeVisible = true
    @State private var showSettings = false
    @State private var showExport = false
    @State private var showHistory = false
    @State private var savedToast = false
    @State private var focusHint = false
    /// 当前这次录音对应的记录；每确定一句就更新一次
    @State private var currentRecording: Recording?
    @State private var savedEmbeddingCount = 0

    @AppStorage(DisplaySettings.fontSizeKey) private var fontSize = DisplaySettings.defaultFontSize
    @AppStorage(DisplaySettings.alignmentKey) private var alignment = SubtitleAlignment.leading
    @AppStorage(DisplaySettings.fadeHistoryKey) private var fadeHistory = true
    @AppStorage(DeveloperSettings.enabledKey) private var developerMode = false
    @AppStorage(DeveloperSettings.overlayKey) private var resourceOverlay = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if transcriber.hasContent {
                SubtitleStage(
                    segments: transcriber.segments,
                    volatileText: transcriber.volatileText,
                    speakerProfiles: transcriber.speakerProfiles,
                    fontSize: fontSize,
                    alignment: alignment,
                    fadeHistory: fadeHistory,
                    topInset: chromeVisible ? 96 : 40,
                    bottomInset: chromeVisible ? 190 : 60
                )
                .transition(.opacity)
            } else {
                EmptyStateView(isListening: transcriber.isListening, locale: transcriber.locale)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }

            VStack(spacing: 0) {
                if chromeVisible {
                    TopBar(
                        transcriber: transcriber,
                        onSettings: { showSettings = true }
                    )
                    .guardZone(extra: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 0))
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer(minLength: 0)
                if focusHint {
                    Text("轻点屏幕显示控件")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.bottom, 24)
                        .transition(.opacity)
                }
                if savedToast {
                    Label("已保存到历史记录", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.bottom, 12)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                if chromeVisible {
                    BottomBar(
                        transcriber: transcriber,
                        onHistory: { showHistory = true },
                        onExport: { showExport = true }
                    )
                    .guardZone(extra: EdgeInsets(top: 28, leading: 0, bottom: 0, trailing: 0))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }

            StatusOverlay(transcriber: transcriber)

            if developerMode && resourceOverlay {
                VStack {
                    ResourceOverlay()
                        .padding(.top, chromeVisible ? 64 : 8)
                    Spacer()
                }
            }
        }
        .contentShape(Rectangle())
        // 双击进入专注模式（只留字幕），避免单击误触；专注模式下轻点任意处恢复
        .onTapGesture(count: 2) {
            guard chromeVisible else { return }
            withAnimation(.smooth(duration: 0.3)) { chromeVisible = false }
            flashFocusHint()
        }
        .onTapGesture {
            guard !chromeVisible else { return }
            withAnimation(.smooth(duration: 0.3)) { chromeVisible = true }
        }
        .animation(.smooth(duration: 0.4), value: transcriber.hasContent)
        .preferredColorScheme(.dark)
        .statusBarHidden(!chromeVisible)
        .persistentSystemOverlays(chromeVisible ? .automatic : .hidden)
        .sensoryFeedback(trigger: transcriber.isListening) { _, listening in
            listening ? .start : .stop
        }
        .onChange(of: transcriber.isListening) { _, listening in
            // 录音时保持屏幕常亮；停止后若控件被隐藏，自动唤回，方便分享
            UIApplication.shared.isIdleTimerDisabled = listening
            if listening {
                currentRecording = nil
                savedEmbeddingCount = 0
            } else {
                withAnimation(.smooth) { chromeVisible = true }
            }
        }
        .onChange(of: transcriber.phase) { old, new in
            if old == .finishing, new == .idle, currentRecording != nil {
                saveProgress(transcriber.segments)
                flashSavedToast()
            }
        }
        .onChange(of: transcriber.segments) { _, segments in
            saveProgress(segments)
        }
        .task { await transcriber.loadLocales() }
        .onAppear {
            transcriber.knownVoices = voiceprints.map(\.known)
            transcriber.vocabulary = VocabularyStore.shared.terms
        }
        .onChange(of: VocabularyStore.shared.terms) { _, terms in
            transcriber.vocabulary = terms
        }
        .onChange(of: voiceprints.map(\.updatedAt)) {
            transcriber.knownVoices = voiceprints.map(\.known)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(transcriber: transcriber)
        }
        .sheet(isPresented: $showExport) {
            ExportSheet(transcript: transcriber.transcript)
        }
        .sheet(isPresented: $showHistory) {
            HistoryView()
        }
    }

    /// 每确定一句就写入数据库：一次录音对应一条记录。
    private func saveProgress(_ segments: [TranscriptSegment]) {
        guard !segments.isEmpty else { return }
        let transcript = transcriber.transcript
        let recording: Recording
        if let currentRecording {
            recording = currentRecording
        } else {
            recording = Recording(createdAt: transcript.startedAt, localeIdentifier: transcript.localeIdentifier)
            context.insert(recording)
            currentRecording = recording
        }
        recording.update(with: transcript)
        if !transcriber.speakerProfiles.isEmpty, let voice = context.voice(for: recording, create: true) {
            voice.speakerProfiles = transcriber.speakerProfiles
            // 每句声纹的 JSON 会越来越大：录音中每 10 句写一次，停止时再完整写一次
            let embeddings = transcriber.segmentEmbeddings
            if !transcriber.isListening || embeddings.count - savedEmbeddingCount >= 10 {
                voice.segmentEmbeddings = embeddings
                savedEmbeddingCount = embeddings.count
            }
        }
        try? context.save()
    }

    private func flashFocusHint() {
        withAnimation(.smooth) { focusHint = true }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            withAnimation(.smooth(duration: 0.6)) { focusHint = false }
        }
    }

    private func flashSavedToast() {
        withAnimation(.smooth) { savedToast = true }
        Task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.smooth) { savedToast = false }
        }
    }
}

#Preview {
    ContentView()
        .modelContainer(for: [Recording.self, RecordingVoice.self, Voiceprint.self], inMemory: true)
}

private extension View {
    /// 防误触区：控件栏周围一圈（含额外留白）吞掉点击，不会误触发专注模式。
    func guardZone(extra: EdgeInsets) -> some View {
        self
            .frame(maxWidth: .infinity)
            .padding(extra)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {}
            .onTapGesture {}
    }
}
