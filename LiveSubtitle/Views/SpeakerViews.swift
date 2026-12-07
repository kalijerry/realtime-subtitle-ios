import SwiftData
import SwiftUI

// MARK: - 设置页：说话人区分

struct SpeakerSettingsSection: View {
    let transcriber: LiveTranscriber
    @Query private var voiceprints: [Voiceprint]

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { transcriber.diarizationEnabled },
                set: { transcriber.diarizationEnabled = $0 }
            )) {
                Label("区分不同说话人", systemImage: "person.2.wave.2")
            }
            .disabled(transcriber.isListening)

            if transcriber.diarizationEnabled {
                SpeakerModelStatusRow(store: transcriber.speakerModel)
            }

            NavigationLink {
                VoiceprintLibraryView()
            } label: {
                LabeledContent {
                    Text(voiceprints.isEmpty ? "空" : "\(voiceprints.count) 人")
                } label: {
                    Label("声纹库", systemImage: "waveform.badge.person.crop")
                }
            }
        } header: {
            Text("说话人")
        } footer: {
            Text("用开源 CAM++ 声纹模型（3D-Speaker，中文 20 万人训练，约 29 MB）在本机给每句话提取声纹，自动标出「说话人 A / B」。在历史记录里给说话人起名字后会存进声纹库，以后录音会直接认出这个人。")
        }
    }
}

struct SpeakerModelStatusRow: View {
    let store: SpeakerModelStore

    var body: some View {
        switch store.state {
        case .notDownloaded:
            Button {
                store.prepare()
            } label: {
                LabeledContent("声纹模型") {
                    Label("下载（约 29 MB）", systemImage: "arrow.down.circle")
                }
            }
        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("声纹模型", value: "下载中 \(Int(progress * 100))%")
                ProgressView(value: progress)
            }
        case .loading:
            LabeledContent("声纹模型") { ProgressView() }
        case .installed, .ready:
            LabeledContent("声纹模型") {
                Label("已就绪，可离线使用", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    store.prepare()
                } label: {
                    LabeledContent("声纹模型") {
                        Label("重试", systemImage: "arrow.clockwise")
                    }
                }
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 声纹库

struct VoiceprintLibraryView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Voiceprint.updatedAt, order: .reverse) private var voiceprints: [Voiceprint]
    @State private var renaming: Voiceprint?
    @State private var draftName = ""

    var body: some View {
        Group {
            if voiceprints.isEmpty {
                ContentUnavailableView(
                    "声纹库是空的",
                    systemImage: "waveform.badge.person.crop",
                    description: Text("在历史记录里点一位说话人，给 TA 起个名字，就会存进这里。以后录音时会自动认出来。")
                )
            } else {
                List {
                    ForEach(voiceprints) { voiceprint in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(voiceprint.name)
                                .font(.headline)
                            Text("已学习 \(TranscriptExporter.clock(voiceprint.totalSeconds)) 语音 · 更新于 \(voiceprint.updatedAt.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            draftName = voiceprint.name
                            renaming = voiceprint
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets { context.delete(voiceprints[index]) }
                        try? context.save()
                    }
                }
            }
        }
        .navigationTitle("声纹库")
        .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("名字", text: $draftName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let renaming, !name.isEmpty {
                    renaming.name = name
                    renaming.updatedAt = .now
                    try? context.save()
                }
            }
        } message: {
            Text("只改声纹库里的名字；已有记录里的名字不变。")
        }
    }
}

// MARK: - 人工核对：给说话人命名、关联声纹库、合并

struct SpeakerEditSheet: View {
    @Bindable var recording: Recording
    @Bindable var voice: RecordingVoice
    let speakerID: Int

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query(sort: \Voiceprint.name) private var voiceprints: [Voiceprint]

    @State private var name = ""
    @State private var linkedID: UUID?
    @State private var saveToLibrary = true

    private var directory: SpeakerDirectory { recording.transcript(with: voice).speakers }
    private var profile: SpeakerProfile? { voice.speakerProfiles.first { $0.id == speakerID } }
    private var slot: Int { directory.slot(for: speakerID) ?? 0 }

    /// 声纹库按与这位说话人的相似度排序
    private var candidates: [(Voiceprint, Float)] {
        guard let vector = profile?.vector, vector.count == VoiceVector.dimension else {
            return voiceprints.map { ($0, -1) }
        }
        return voiceprints
            .map { ($0, VoiceVector.cosine(vector, $0.vector)) }
            .sorted { $0.1 > $1.1 }
    }

    private var others: [Int] { directory.ids.filter { $0 != speakerID } }
    private var hasVoice: Bool { (profile?.vector.count ?? 0) == VoiceVector.dimension }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        SpeakerTag(slot: slot, name: directory.name(for: speakerID), recognized: linkedID != nil)
                        Spacer()
                        if let profile {
                            Text("共 \(TranscriptExporter.clock(profile.seconds))")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    TextField("名字，例如：张老师", text: $name)
                        .onChange(of: name) { _, newValue in
                            // 改了名字就不再沿用关联的声纹库条目，除非名字一致
                            if let linked = voiceprints.first(where: { $0.id == linkedID }), linked.name != newValue {
                                linkedID = nil
                            }
                        }
                } footer: {
                    if profile?.confirmed == true {
                        Label("已人工核对", systemImage: "checkmark.seal")
                    }
                }

                if !voiceprints.isEmpty {
                    Section {
                        ForEach(candidates, id: \.0.id) { voiceprint, similarity in
                            Button {
                                linkedID = voiceprint.id
                                name = voiceprint.name
                            } label: {
                                HStack {
                                    Text(voiceprint.name).foregroundStyle(.primary)
                                    Spacer()
                                    if similarity > -1 {
                                        Text("相似度 \(Int(max(similarity, 0) * 100))%")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(similarity >= VoiceVector.recognitionThreshold ? .green : .secondary)
                                    }
                                    if linkedID == voiceprint.id {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    }
                                }
                            }
                        }
                    } header: {
                        Text("是声纹库里的这个人？")
                    } footer: {
                        Text("选中后，这次的声音会并入 TA 的声纹，以后认得更准。")
                    }
                }

                if linkedID == nil && hasVoice {
                    Section {
                        Toggle("存进声纹库，以后自动认出", isOn: $saveToLibrary)
                    }
                }

                if !others.isEmpty {
                    Section {
                        ForEach(others, id: \.self) { other in
                            Button {
                                recording.merge(speaker: speakerID, into: other, voice: voice)
                                try? context.save()
                                dismiss()
                            } label: {
                                Label {
                                    Text("其实是「\(directory.name(for: other) ?? "")」，合并过去")
                                } icon: {
                                    Image(systemName: "arrow.triangle.merge")
                                }
                            }
                        }
                    } header: {
                        Text("认错了？")
                    }
                }
            }
            .navigationTitle("核对说话人")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && linkedID == nil)
                }
            }
            .onAppear {
                name = profile?.name ?? ""
                linkedID = profile?.voiceprintID
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var voiceprintID = linkedID
        if let profile, hasVoice {
            if let linked = voiceprints.first(where: { $0.id == linkedID }) {
                // 只在第一次核对时学习，避免同一段声音被重复累加
                if profile.voiceprintID != linked.id || !profile.confirmed {
                    linked.absorb(profile.vector, seconds: profile.seconds)
                }
            } else if saveToLibrary, !trimmed.isEmpty {
                let voiceprint = Voiceprint(name: trimmed, vector: profile.vector, seconds: profile.seconds)
                context.insert(voiceprint)
                voiceprintID = voiceprint.id
            }
        }
        voice.updateSpeaker(speakerID, name: trimmed.isEmpty ? nil : trimmed, voiceprintID: voiceprintID)
        try? context.save()
        dismiss()
    }
}
