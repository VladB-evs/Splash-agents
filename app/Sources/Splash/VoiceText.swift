import Foundation

/// What a voice chat asks of the model, and what it speaks of the reply.
enum VoiceText {
    static let instructions = """
        You are in a voice chat: the user hears your words and speaks to you. Speak like a person in a \
        conversation. Answer in one to three short sentences. Never use lists, bullet points, headings, tables, \
        code, emoji or Markdown. If there is much to say, give the main point and ask whether the user wants more.
        """
    static let code = "I put the code in the chat."
    /// Added for the voice that performs these.
    static let tags = """
        Your voice can perform sounds. Where a person would, write [laugh], [chuckle], [sigh] or [cough] in the \
        sentence, exactly so. Use them rarely. Let your words and punctuation show how you feel.
        """

    /// `text` without the sounds' tags.
    static func untagged(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s*\[(laugh|chuckle|sigh|cough)\]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// `text` cut between words into parts of at most `length` characters.
    static func parts(of text: String, upTo length: Int) -> [String] {
        text.split(separator: " ").reduce(into: []) { parts, word in
            if let last = parts.last, last.count + word.count < length {
                parts[parts.count - 1] = last + " " + word
            } else {
                parts.append(String(word))
            }
        }
    }

    /// The sentences of `text` after `offset` that are complete, or all that is left once the reply is `done`;
    /// `offset` moves past them. `text` only grows from one call to the next.
    static func sentences(of text: String, from offset: inout Int, done: Bool) -> [String] {
        var found: [String] = []
        func take(_ part: Substring) {
            offset += part.utf8.count
            let words = spoken(String(part))
            if !words.isEmpty { found.append(words) }
        }
        while offset < text.utf8.count {
            let rest = text[text.utf8.index(text.startIndex, offsetBy: offset)...]
            if rest.hasPrefix("```") {
                if let close = rest.dropFirst(3).range(of: "```") {
                    offset += rest[..<close.upperBound].utf8.count
                } else if done {
                    offset = text.utf8.count
                } else {
                    break
                }
                found.append(code)
                continue
            }
            let fence = rest.range(of: "```")?.lowerBound
            if let end = boundary(in: rest[..<(fence ?? rest.endIndex)]) {
                take(rest[...end])
            } else if let fence {
                take(rest[..<fence])
            } else if done {
                take(rest)
            } else {
                break
            }
        }
        return found
    }

    /// The last character of the first sentence; a number that starts a list's line ends none.
    private static func boundary(in text: Substring) -> String.Index? {
        var line = text.startIndex
        for index in text.indices {
            let character = text[index]
            if character.isNewline { return index }
            guard ".!?…。！？".contains(character) else { continue }
            let next = text.index(after: index)
            if "。！？".contains(character) { return index }
            guard next < text.endIndex, text[next].isWhitespace else { continue }
            let before = text[line..<index].drop(while: \.isWhitespace)
            if character == ".", !before.isEmpty, before.allSatisfy(\.isNumber) { continue }
            return index
        }
        return nil
    }

    /// `text` without what only the eye reads.
    static func spoken(_ text: String) -> String {
        var words = text
        for (pattern, replacement) in [
            (#"!?\[([^\]]*)\]\([^)]*\)"#, "$1"),
            (#"https?://\S*[^\s.,!?)]"#, "a link"),
            (#"(?m)^\s*(#{1,6}|>|[-*+•]|\d+[.)])\s+"#, ""),
            (#"\*+|`+|~~|__"#, ""),
            (#"[_|]+"#, " "),
            (#"\s+"#, " "),
        ] {
            words = words.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        words.unicodeScalars.removeAll { $0.properties.isEmojiPresentation || $0 == "\u{FE0F}" }
        words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.contains { $0.isLetter || $0.isNumber } ? words : ""
    }
}
