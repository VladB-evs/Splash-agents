import Foundation
import Observation

/// What the user dictated within the last day, the newest first: one file, which holds nothing older.
@MainActor @Observable
final class DictationHistory {
    struct Entry: Codable, Identifiable, Equatable {
        var id = UUID()
        let date: Date
        let text: String
    }

    private(set) var entries: [Entry] = []
    /// Why the file does not hold them.
    private(set) var problem: String?
    @ObservationIgnored private let file: URL
    /// How long an entry stays.
    @ObservationIgnored private let life: TimeInterval
    /// Deletes the oldest entry once its time is over.
    @ObservationIgnored private var expiry: Task<Void, Never>?

    init(file: URL, life: TimeInterval = 24 * 60 * 60) {
        self.file = file
        self.life = life
        entries = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))) ?? []
        prune()
    }

    func add(_ text: String) {
        entries.insert(Entry(date: .now, text: text), at: 0)
        save()
        prune()
    }

    func delete(_ id: UUID) {
        entries.removeAll { $0.id == id }
        save()
    }

    /// Deletes what is too old, and waits for the next.
    private func prune() {
        let kept = entries.filter { Date.now.timeIntervalSince($0.date) < life }
        if kept != entries {
            entries = kept
            save()
        }
        expiry?.cancel()
        guard let oldest = entries.map(\.date).min() else { return }
        expiry = Task { [weak self, life] in
            // This clock also runs while the Mac sleeps.
            try? await Task.sleep(for: .seconds(max(0, oldest.addingTimeInterval(life).timeIntervalSinceNow) + 0.1))
            if !Task.isCancelled { self?.prune() }
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            problem = nil
        } catch {
            problem = "Splash can’t save the history: \(error.localizedDescription)"
        }
    }
}
