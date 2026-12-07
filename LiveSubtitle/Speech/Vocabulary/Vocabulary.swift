import Foundation
import Observation

/// 专有名词库里的一条：正确写法 + 常被识别成的写法（可选）。
/// 例：text = "Claude"，aliases = ["克劳德"]；text = "张伟"（中文名不填别名也能按拼音纠错）。
struct VocabularyTerm: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var text: String
    var aliases: [String] = []
}

/// 专有名词库。条目很少（几十到几百条），存在 UserDefaults 的 JSON 里，不碰数据库。
@MainActor
@Observable
final class VocabularyStore {
    static let shared = VocabularyStore()
    private static let key = "vocabularyTerms"

    private(set) var terms: [VocabularyTerm]

    private init() {
        terms = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([VocabularyTerm].self, from: $0) } ?? []
    }

    func add(text: String, aliases: [String]) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let aliases = aliases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && $0 != text }
        if let index = terms.firstIndex(where: { $0.text == text }) {
            terms[index].aliases = Array(Set(terms[index].aliases + aliases)).sorted()
        } else {
            terms.insert(VocabularyTerm(text: text, aliases: aliases), at: 0)
        }
        save()
    }

    func remove(at offsets: IndexSet) {
        terms.remove(atOffsets: offsets)
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(terms), forKey: Self.key)
    }
}
