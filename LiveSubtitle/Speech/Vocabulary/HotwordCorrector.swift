import Foundation

/// 专有名词纠错：识别出一句话后，按拼音把同音 / 近音的错字换成词库里的正确写法。
///
/// 苹果 SpeechTranscriber 不支持热词，只能在结果上做后处理。做法：
/// - 词库里每个中文写法（正确写法或别名）转成无声调拼音；
/// - 在句子里滑动窗口，拼音一致（3 字以上允许 zh/z、ch/c、sh/s、l/n、前后鼻音的模糊）就替换成正确写法；
/// - 英文词只修正大小写（iphone → iPhone）。
/// 不需要任何模型，用系统自带的汉字转拼音，每句只花几毫秒。
struct HotwordCorrector: Sendable {
    private struct Pattern: Sendable {
        var replacement: String
        var syllables: [String]
    }

    private var patterns: [Pattern] = []
    private var latinTerms: [String] = []

    var isEmpty: Bool { patterns.isEmpty && latinTerms.isEmpty }

    /// 所有词（含别名），给 DictationTranscriber 的原生热词用
    private(set) var contextualStrings: [String] = []

    init(terms: [VocabularyTerm]) {
        var seen = Set<String>()
        for term in terms {
            contextualStrings.append(term.text)
            if term.text.contains(where: { $0.isLetter && $0.isASCII }) { latinTerms.append(term.text) }
            for source in [term.text] + term.aliases {
                let chars = Array(source)
                // 只用纯汉字、至少 2 个字的写法做拼音匹配，避免单字误伤
                guard chars.count >= 2, chars.allSatisfy(Pinyin.isHan) else { continue }
                let syllables = chars.compactMap(Pinyin.of)
                guard syllables.count == chars.count else { continue }
                let key = term.text + "|" + syllables.joined(separator: " ")
                if seen.insert(key).inserted {
                    patterns.append(Pattern(replacement: term.text, syllables: syllables))
                }
            }
        }
        // 长的优先匹配
        patterns.sort { $0.syllables.count > $1.syllables.count }
        latinTerms.sort { $0.count > $1.count }
    }

    func correct(_ text: String) -> String {
        guard !isEmpty else { return text }
        var result = text
        if !patterns.isEmpty { result = correctHan(result) }
        for term in latinTerms {
            result = result.replacingOccurrences(
                of: "\\b" + NSRegularExpression.escapedPattern(for: term) + "\\b",
                with: NSRegularExpression.escapedTemplate(for: term),
                options: [.regularExpression, .caseInsensitive]
            )
        }
        return result
    }

    private func correctHan(_ text: String) -> String {
        let chars = Array(text)
        let syllables = chars.map(Pinyin.of)
        var output = ""
        var i = 0
        outer: while i < chars.count {
            for pattern in patterns {
                let n = pattern.syllables.count
                guard i + n <= chars.count else { continue }
                var matched = true
                for k in 0..<n {
                    guard let s = syllables[i + k], Pinyin.matches(s, pattern.syllables[k], fuzzy: n >= 3) else {
                        matched = false
                        break
                    }
                }
                if matched {
                    output += pattern.replacement
                    i += n
                    continue outer
                }
            }
            output.append(chars[i])
            i += 1
        }
        return output
    }
}

/// 汉字 → 无声调拼音（系统 ICU 转写，带缓存）
enum Pinyin {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [Character: String] = [:]

    static func isHan(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
    }

    static func of(_ ch: Character) -> String? {
        guard isHan(ch) else { return nil }
        if let cached = lock.withLock({ cache[ch] }) { return cached }
        let value = String(ch)
            .applyingTransform(.mandarinToLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false)?
            .lowercased()
            .trimmingCharacters(in: .whitespaces)
        guard let value, !value.isEmpty else { return nil }
        lock.withLock { cache[ch] = value }
        return value
    }

    /// 模糊音：zh/z、ch/c、sh/s、l/n、ang/an、eng/en、ing/in
    static func matches(_ a: String, _ b: String, fuzzy: Bool) -> Bool {
        if a == b { return true }
        guard fuzzy else { return false }
        return normalize(a) == normalize(b)
    }

    static func normalize(_ s: String) -> String {
        var s = s
        for (from, to) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where s.hasPrefix(from) {
            s = to + s.dropFirst(from.count)
        }
        if s.hasPrefix("l") { s = "n" + s.dropFirst() }
        for (from, to) in [("ang", "an"), ("eng", "en"), ("ing", "in")] where s.hasSuffix(from) {
            s = String(s.dropLast(from.count)) + to
        }
        return s
    }
}
