import Foundation

struct DictationWords {
    struct Context {
        let midSentence: Bool
        let needsLeadingSpace: Bool

        init(beforeCaret: String = "") {
            let preceding = beforeCaret.reversed()
                .drop(while: { $0.isWhitespace && !$0.isNewline })
                .drop(while: { "\"“”‘’')]}".contains($0) })
                .first
            midSentence = preceding.map { !$0.isNewline && !".?!…。！？".contains($0) } ?? false
            needsLeadingSpace = beforeCaret.last.map { !$0.isWhitespace && !"([{“‘/-".contains($0) } ?? false
        }
    }

    private struct Match {
        let range: Range<String.Index>
        let spelling: String
        let length: Int
    }

    private let names: [String: String]
    private let prefixes: Set<String>

    /// In alphabetical order.
    static func entries(in list: String) -> [String] {
        let entries = list.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return Set(entries).filter { !$0.isEmpty }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The list with one more entry. A new spelling of the same letters replaces the old one.
    static func adding(_ entry: String, to list: String) -> String {
        replacing(spellings(of: entry, in: list), with: [entry], in: list)
    }

    /// The entries that only differ from this one in case, spaces or punctuation.
    static func spellings(of entry: String, in list: String) -> [String] {
        func letters(_ entry: String) -> String { entry.lowercased().filter(isLetterOrNumber) }
        return entries(in: list).filter { letters($0) == letters(entry) }
    }

    static func replacing(_ old: [String], with new: [String], in list: String) -> String {
        let others = entries(in: list).filter { !old.contains($0) }
        return entries(in: (others + new).joined(separator: "\n")).joined(separator: "\n")
    }

    init(_ entries: [String]) {
        var names: [String: String] = [:]
        var prefixes = Set<String>()
        for entry in entries {
            let name = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.first.map(Self.isLetterOrNumber) == true,
                  name.last.map(Self.isLetterOrNumber) == true,
                  name.allSatisfy({ Self.isLetterOrNumber($0) || Self.isSeparator($0) }) else { continue }

            var key = ""
            for character in name where Self.isLetterOrNumber(character) {
                if !key.isEmpty { prefixes.insert(key) }
                key += character.lowercased()
            }
            if names[key] == nil { names[key] = name }
        }
        self.names = names
        self.prefixes = prefixes
    }

    func format(_ transcript: String, after context: Context = Context(), lowercase: Bool = false,
                final: Bool = true) -> String {
        var text = lowercase ? transcript.lowercased() : transcript
        if context.midSentence, let first = text.firstIndex(where: Self.isLetterOrNumber), text[first].isUppercase,
           !text[..<first].contains(where: \.isNewline) {
            let word = text[first...].prefix(while: Self.isLetterOrNumber)
            if word != "I", !word.dropFirst().contains(where: \.isUppercase) {
                text.replaceSubrange(first...first, with: text[first].lowercased())
            }
        }
        if !names.isEmpty {
            text = respell(text, final: final)
        }
        if context.needsLeadingSpace, let first = text.first,
           Self.isLetterOrNumber(first) || "(\"“‘".contains(first) {
            return " " + text
        }
        return text
    }

    private func respell(_ text: String, final: Bool) -> String {
        var matches: [Match] = []
        var stop = text.endIndex
        for index in text.indices where Self.isLetterOrNumber(text[index]) {
            guard index == text.startIndex || !Self.isWordCharacter(text[text.index(before: index)]) else { continue }
            if collectMatches(in: text, from: index, final: final, into: &matches) {
                stop = index
                break
            }
        }
        if stop != text.endIndex {
            for match in matches.reversed() where match.range.upperBound > stop {
                stop = min(stop, match.range.lowerBound)
            }
        }

        var selected: [Match] = []
        let ranked = matches.sorted {
            if $0.length != $1.length { return $0.length > $1.length }
            return $0.range.lowerBound < $1.range.lowerBound
        }
        for match in ranked where match.range.upperBound <= stop {
            if !selected.contains(where: { $0.range.overlaps(match.range) }) { selected.append(match) }
        }

        var result = ""
        var copied = text.startIndex
        for match in selected.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            result += text[copied..<match.range.lowerBound]
            result += match.spelling
            copied = match.range.upperBound
        }
        result += text[copied..<stop]
        if stop != text.endIndex {
            while result.last?.isWhitespace == true { result.removeLast() }
        }
        return result
    }

    /// Returns whether more text could finish a match at this position.
    private func collectMatches(in text: String, from start: String.Index, final: Bool, into matches: inout [Match]) -> Bool {
        var index = start
        var key = ""
        while index < text.endIndex, Self.isLetterOrNumber(text[index]) {
            key += text[index].lowercased()
            text.formIndex(after: &index)

            let name = names[key]
            let extends = prefixes.contains(key)
            guard name != nil || extends else { break }
            if let name, let boundary = Self.ending(in: text, at: index, after: key, final: final) {
                if !final, boundary == text.endIndex { return true }
                matches.append(Match(range: start..<boundary, spelling: name + text[index..<boundary], length: key.count))
            }
            if !final, index == text.endIndex { return true }
            guard extends else { break }

            var dot = false
            var space = false
            while index < text.endIndex, Self.isSeparator(text[index]) {
                let separator = text[index]
                // A dot adjacent to whitespace or another dot can end a sentence.
                if separator == ".", dot || space { return false }
                if separator.isWhitespace, dot { return false }
                dot = dot || separator == "."
                space = space || separator.isWhitespace
                text.formIndex(after: &index)
            }
            if !final, index == text.endIndex { return true }
        }
        return false
    }

    private static func ending(in text: String, at index: String.Index, after key: String, final: Bool) -> String.Index? {
        guard index < text.endIndex else { return index }
        let character = text[index]
        if !isWordCharacter(character), character != "'", character != "’" { return index }

        var suffix = index
        if character == "e" || character == "E" {
            guard ["s", "x", "z", "ch", "sh"].contains(where: key.hasSuffix) else { return nil }
            text.formIndex(after: &suffix)
            if !final, suffix == text.endIndex { return suffix }
        } else if character == "'" || character == "’" {
            text.formIndex(after: &suffix)
            if suffix == text.endIndex { return suffix }
        }
        if suffix < text.endIndex, text[suffix] == "s" || text[suffix] == "S" {
            text.formIndex(after: &suffix)
            return suffix == text.endIndex || !isWordCharacter(text[suffix]) ? suffix : nil
        }
        return isWordCharacter(character) ? nil : index
    }

    private static func isLetterOrNumber(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        isLetterOrNumber(character) || character == "_"
    }

    private static func isSeparator(_ character: Character) -> Bool {
        ".-‐‑".contains(character) || (character.isWhitespace && !character.isNewline)
    }
}
