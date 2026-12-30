import Foundation
import Observation

/// What the agents know of the user: one Markdown file with a `## ` heading for each category.
@MainActor @Observable
final class Memory {
    struct Suggestion: Identifiable, Equatable {
        let id = UUID()
        let category: String
        var text: String
        /// `yyyy-MM-dd`, the last day it holds; nil for good.
        let until: String?
    }

    /// The categories that go with every message.
    static let always = ["About me", "Short-term"]
    static let empty = "## About me\n\n## Short-term\n\n## Personal\n\n## Work\n\n## Diet\n"

    /// Offered to the user, not yet saved.
    private(set) var suggestions: [Suggestion] = []
    private(set) var problem: String?
    /// Counts the writes, so that views read the file again.
    private(set) var revision = 0
    @ObservationIgnored let file: URL

    init(file: URL) {
        self.file = file
        if let text = read(), Self.current(text) != text { write(Self.current(text)) }
    }

    /// Nil for a file that can't be read, which is then never written over.
    private func read() -> String? {
        guard FileManager.default.fileExists(atPath: file.path) else { return Self.empty }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    /// The file without what has expired.
    var text: String {
        _ = revision
        return Self.current(read() ?? "")
    }

    func write(_ text: String) {
        guard read() != nil else { return problem = "Splash can’t read \(file.path). Your changes are not saved." }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            problem = nil
            revision += 1
        } catch {
            problem = "Splash can’t save your memory: \(error.localizedDescription)"
        }
    }

    /// `yyyy-MM-dd` where the user is.
    static var today: String {
        Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    }

    /// Leaves out the lines that end with `(until yyyy-MM-dd)` for a day before today.
    static func current(_ text: String) -> String {
        let today = today
        return text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            guard let match = line.firstMatch(of: /\(until (\d{4}-\d{2}-\d{2})\)\s*$/) else { return true }
            return String(match.1) >= today
        }.joined(separator: "\n")
    }

    /// The categories in the file's order, each with what is written under it.
    static func sections(_ text: String) -> [(name: String, body: String)] {
        var sections: [(name: String, lines: [Substring])] = [(always[0], [])]
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("## ") {
                let name = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                if let index = sections.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    sections.append(sections.remove(at: index))
                } else {
                    sections.append((name, []))
                }
            } else {
                sections[sections.count - 1].lines.append(line)
            }
        }
        return sections.map { ($0.name, $0.lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// The part of the system prompt on the user.
    var prompt: String {
        let sections = Self.sections(text)
        let known = sections.filter { section in Self.always.contains { $0.caseInsensitiveCompare(section.name) == .orderedSame } }
        let others = sections.filter { section in !known.contains { $0.name == section.name } }
        let saved = others.filter { !$0.body.isEmpty }.map(\.name)
        var parts = ["""
            Today is \(Date.now.formatted(.dateTime.weekday(.wide))), \(Self.today).
            You have a memory about the user. Use it only when it is relevant, and do not list it unasked.
            - When the user tells you a lasting fact about themselves, or a coming event, and it is not in \
            your memory, call remember. The app asks the user before it saves. Categories: \
            \(sections.map(\.name).joined(separator: ", ")).
            """]
        if !saved.isEmpty {
            parts.append("""
                - Saved notes you have not read: \(saved.joined(separator: ", ")). Call read_memory before you \
                answer, if one of these can change the answer. Do not ask the user for what your memory can tell you.
                """)
        }
        parts += known.filter { !$0.body.isEmpty }.map { "Memory, \($0.name):\n\($0.body)" }
        return parts.joined(separator: "\n")
    }

    /// The tool result of `read_memory`.
    func body(of category: String) -> String? {
        Self.sections(text).first { $0.name.caseInsensitiveCompare(category) == .orderedSame }?.body
    }

    /// Shows the user a card for it; false for what is saved or offered already.
    func suggest(_ suggestion: Suggestion) -> Bool {
        guard !text.localizedCaseInsensitiveContains(suggestion.text),
              !suggestions.contains(where: { $0.text.caseInsensitiveCompare(suggestion.text) == .orderedSame })
        else { return false }
        suggestions.append(suggestion)
        return true
    }

    /// Saves the card's text under its category, or drops it for nil.
    func decide(_ id: UUID, save text: String?) {
        guard let index = suggestions.firstIndex(where: { $0.id == id }) else { return }
        let suggestion = suggestions[index]
        if let text = text?.split(whereSeparator: \.isNewline).joined(separator: " "), !text.isEmpty {
            let line = "- \(text)" + (suggestion.until.map { " (until \($0))" } ?? "")
            let updated = Self.adding(line, to: suggestion.category, in: self.text)
            write(updated)
            guard problem == nil else { return }
        }
        suggestions.remove(at: index)
    }

    /// `text` with `line` at the end of the category, which is added if missing.
    static func adding(_ line: String, to category: String, in text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        func heading(_ line: String) -> Bool { line.hasPrefix("## ") }
        guard let start = lines.firstIndex(where: {
            heading($0) && $0.dropFirst(3).trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(category) == .orderedSame
        }) else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n## \(category)\n\(line)\n"
        }
        let end = lines[(start + 1)...].firstIndex(where: heading) ?? lines.endIndex
        var at = end
        while at > start + 1, lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
        lines.insert(line, at: at)
        // A blank line stays before the next heading.
        if at + 1 < lines.count, heading(lines[at + 1]) { lines.insert("", at: at + 1) }
        return lines.joined(separator: "\n")
    }
}
