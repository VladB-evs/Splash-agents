import Foundation

/// A word of the user's dictionary, such as a name, which speech recognition writes in other ways.
struct DictationWord: Codable, Identifiable, Equatable {
    var id = UUID()
    var word: String
    /// Other ways it is written, with commas between, for those that do not sound the same.
    var heard = ""

    /// `text` with each of `words` written as the dictionary has it: where it sounds the same, is written as in
    /// `heard`, or comes near it and is no common word.
    static func correct(_ text: String, with words: [DictationWord]) -> String {
        var same: [String: String] = [:], near: [String: String] = [:], frames: [String: String] = [:]
        for entry in words {
            let word = entry.word.trimmingCharacters(in: .whitespaces)
            for form in [word] + entry.heard.components(separatedBy: ",") {
                let sound = parts(of: form).map { sound(of: form[$0]) }.joined()
                if !sound.isEmpty { same[sound] = word }
            }
            let rough = parts(of: word).map { roughSound(of: word[$0]) }.joined()
            // Too many words come near a short one.
            guard rough.count >= 4 else { continue }
            near[rough] = word
            frames[frame(of: rough)] = word
        }
        guard !same.isEmpty else { return text }
        // One more than the dictionary's longest: a name is often heard as two words.
        let most = words.flatMap { [$0.word] + $0.heard.components(separatedBy: ",") }.map { parts(of: $0).count }.max()! + 1

        var result = "", at = text.startIndex
        let found = parts(of: text)
        var index = 0
        while index < found.count {
            var sound = "", rough = "", rare = false, taken = 0
            // The shortest first, so that a match takes no word beside it.
            for end in index..<min(index + most, found.count) {
                if end > index, ![" ", "-"].contains(text[found[end - 1].upperBound..<found[end].lowerBound]) { break }
                let part = text[found[end]]
                sound += Self.sound(of: part)
                rough += roughSound(of: part)
                rare = rare || !common.contains(part.lowercased())
                var word = same[sound]
                if rare { word = word ?? near[rough] }
                // The recognizer took it for another name.
                if rare, end == index, part.first!.isUppercase { word = word ?? frames[frame(of: rough)] }
                guard let word else { continue }
                result += text[at..<found[index].lowerBound] + word
                at = found[end].upperBound
                taken = end - index
                break
            }
            index += taken + 1
        }
        return result + text[at...]
    }

    /// Whether `word` is one of the common English words.
    static func isCommon(_ word: String) -> Bool { common.contains(word.lowercased()) }

    /// The letters and digits of `text`, in lower case.
    static func letters(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// How alike `first` and `second` sound as they are written, from 0 to 1.
    static func closeness(_ first: String, _ second: String) -> Double {
        let sounds = [first, second].map { text in Array(parts(of: text).map { roughSound(of: text[$0]) }.joined()) }
        guard let longest = sounds.map(\.count).max(), longest > 0 else { return 0 }
        // The letters to add, drop or change.
        var changes = Array(0...sounds[1].count)
        for (row, letter) in sounds[0].enumerated() {
            var next = [row + 1]
            for (column, other) in sounds[1].enumerated() {
                next.append(min(changes[column] + (letter == other ? 0 : 1), changes[column + 1] + 1, next[column] + 1))
            }
            changes = next
        }
        return 1 - Double(changes.last!) / Double(longest)
    }

    /// About 25,000 common English words, from the vocabulary of the Qwen models.
    private static let common = Set((Bundle.resources.url(forResource: "common", withExtension: "txt", subdirectory: "Words")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "").split(separator: "\n").map(String.init))

    private static func parts(of text: String) -> [Range<String.Index>] {
        text.ranges(of: /[\p{L}\p{N}]+/)
    }

    /// How `word` sounds: the same for "Vercel" and "Versal", or "Supabase" and "superbase".
    private static func sound(of word: Substring) -> String {
        let sound = consonants.replaced(in: word.lowercased(), then: [
            ("oo", "u"), ("(?<=.)(ey|ie|ee|y)$", "i"), ("(?<=[^aeiou])e$", ""), ("[aeiou]l$", "l"),
            ("(?<=.)[eao]r(?![aeiou])", "a"), ("(.)\\1+", "$1"),
        ])
        // Too short to tell from a common word: "Ann" is not "an".
        return sound.count < 3 ? word.lowercased() : sound
    }

    /// How `word` sounds with only three vowels, A, I and O: the same for "Romi", "Roomy" and "Roamey".
    private static func roughSound(of word: Substring) -> String {
        consonants.replaced(in: word.lowercased(), then: [
            ("x", "ks"), ("(?<=.[^aeiouy])e(?=s?$)", ""), ("[aeiou]l$", "l"), ("(?<=.)[aeiou]r(?![aeiouy])", "A"),
            ("[aeiouy]*[ou][aeiouy]*w?", "O"), ("[aeiou]*a[aeiouy]*", "A"), ("(?<!^)y|[eiy]+", "I"), ("(.)\\1+", "$1"),
        ])
    }

    private static let consonants = [("ph", "f"), ("ck", "k"), ("c(?=[eiy])", "s"), ("c(?!h)", "k"), ("q", "k"), ("z", "s")]

    /// The start and the consonants of a rough sound: the same for "Romi" and "Rome".
    private static func frame(of rough: String) -> String {
        rough.prefix(2) + rough.dropFirst(2).filter { !"AIO".contains($0) }
    }
}

private extension [(String, String)] {
    /// `text` with these patterns replaced in order, and then those of `more`.
    func replaced(in text: String, then more: [(String, String)]) -> String {
        (self + more).reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: .regularExpression) }
    }
}
