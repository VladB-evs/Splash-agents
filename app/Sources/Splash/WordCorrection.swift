import Foundation

/// A word that the user corrected in the text that dictation pasted.
struct WordCorrection: Equatable {
    /// As dictation wrote it, and as the user did.
    let heard, word: String

    /// Reads the text field for half a minute after a paste of `text` made it `before`, for the first word corrected.
    @MainActor
    static func watch(_ before: String, pasted text: String, read: () -> String?) async -> WordCorrection? {
        guard before.count < 50_000, let range = before.range(of: text, options: .backwards) else { return nil }
        let first = words(before[..<range.lowerBound]).count
        let pasted = first..<first + words(text[...]).count
        var last = before, quiet = 0, found: WordCorrection?
        for _ in 0..<60 {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return nil }
            // The field is gone, or its text was sent.
            guard let now = read() else { return found }
            if now.allSatisfy(\.isWhitespace), found != nil { return found }
            if now == last {
                // The user has finished the word.
                quiet += 1
                if quiet >= 5, found != nil { return found }
                continue
            }
            quiet = 0
            last = now
            found = correction(from: words(before[...]), to: words(now[...]), within: pasted)
        }
        return found
    }

    private static func words(_ text: Substring) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }

    /// The first word of `new` that stands where one or two words of `old` did, those at `pasted`.
    private static func correction(from old: [Substring], to new: [Substring], within pasted: Range<Int>) -> WordCorrection? {
        var removed = Set<Int>(), added = Set<Int>()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var before = 0, after = 0
        while before < old.count || after < new.count {
            var gone: [Int] = [], come: [Int] = []
            while removed.contains(before) { gone.append(before); before += 1 }
            while added.contains(after) { come.append(after); after += 1 }
            if gone.isEmpty, come.isEmpty { before += 1; after += 1; continue }
            guard (1...2).contains(gone.count), come.count == 1, gone.allSatisfy(pasted.contains) else { continue }
            let found = WordCorrection(heard: bare(gone.map { String(old[$0]) }.joined(separator: " ")), word: bare(String(new[come[0]])))
            if found.isName { return found }
        }
        return nil
    }

    /// `text` with no marks around it and no possessive.
    private static func bare(_ text: String) -> String {
        text.trimmingCharacters(in: .alphanumerics.inverted).replacing(/['’]s$/, with: "")
    }

    /// Whether it is a name or the like that was heard wrong, not a change of mind or of a common word.
    private var isName: Bool {
        word.count >= 3 && word.count <= 40 && word.wholeMatch(of: /[\p{L}\p{N}.'’-]+/) != nil && word.contains(where: \.isLetter)
            && DictationWord.letters(word) != DictationWord.letters(heard)
            && !DictationWord.isCommon(word) && DictationWord.closeness(heard, word) >= 0.4
    }
}
