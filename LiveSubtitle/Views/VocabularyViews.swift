import SwiftUI

/// 设置页「识别」分区：识别引擎 + 专有名词库入口
struct RecognitionSettingsSection: View {
    let transcriber: LiveTranscriber
    @State private var store = VocabularyStore.shared

    var body: some View {
        Section {
            Picker("识别引擎", selection: Binding(
                get: { transcriber.engine },
                set: { transcriber.engine = $0 }
            )) {
                ForEach(LiveTranscriber.Engine.allCases) { Text($0.title).tag($0) }
            }
            .disabled(transcriber.isListening)

            NavigationLink {
                VocabularyView()
            } label: {
                LabeledContent {
                    Text(store.terms.isEmpty ? "空" : "\(store.terms.count) 个")
                } label: {
                    Label("专有名词库", systemImage: "character.book.closed")
                }
            }
        } header: {
            Text("识别")
        } footer: {
            Text("专有名词库对两种引擎都有效：识别出一句后按拼音把同音、近音的错字换成正确写法，英文词自动修正大小写；声纹库里的人名会自动加入。「听写」引擎还会在识别时直接偏向这些词，适合中英混说和术语多的场景，可在开发者模式的朗读测试里对比两种引擎。")
        }
    }
}

/// 专有名词库：正确写法 + 常被识别成的写法
struct VocabularyView: View {
    @State private var store = VocabularyStore.shared
    @State private var text = ""
    @State private var aliases = ""
    @FocusState private var focused: Bool

    var body: some View {
        Form {
            Section {
                TextField("正确写法，如 Claude、张伟、TestFlight", text: $text)
                    .focused($focused)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                TextField("常被识别成（可选，用逗号分隔），如 克劳德", text: $aliases)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("加入词库") {
                    store.add(text: text, aliases: aliases.split(whereSeparator: { ",，、 ".contains($0) }).map(String.init))
                    text = ""
                    aliases = ""
                    focused = true
                }
                .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: {
                Text("中文词不填别名也能按拼音纠错；英文词建议填上常被识别成的中文写法。")
            }

            if !store.terms.isEmpty {
                Section("已有 \(store.terms.count) 个") {
                    ForEach(store.terms) { term in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(term.text)
                            if !term.aliases.isEmpty {
                                Text("常被识别成：" + term.aliases.joined(separator: "、"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { store.remove(at: $0) }
                }
            }
        }
        .navigationTitle("专有名词库")
        .navigationBarTitleDisplayMode(.inline)
    }
}
