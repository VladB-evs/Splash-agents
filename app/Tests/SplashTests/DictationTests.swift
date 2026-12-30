import AppKit
import SwiftUI
import Testing

@testable import Splash

@MainActor
@Suite struct DictationTests {
    @Test func theDictionaryWritesWordsThatSoundTheSame() {
        let words = [DictationWord(word: "Romi"), DictationWord(word: "Vercel"), DictationWord(word: "Supabase"),
                     DictationWord(word: "Ann"), DictationWord(word: "Kubernetes", heard: "cooper netties, K8s"), DictationWord(word: "")]
        for (heard, written) in [
            ("Can you ask Romy to deploy on Versal, and move it to Superbase?", "Can you ask Romi to deploy on Vercel, and move it to Supabase?"),
            ("I told Romey I use super base.", "I told Romi I use Supabase."),
            ("Romy's site\n- versal\n- super-base", "Romi's site\n- Vercel\n- Supabase"),
            // As dictation wrote the name on one day.
            ("Roomy, Roomey, roamy, Rome, Roe Me and Romi", "Romi, Romi, Romi, Romi, Romi and Romi"),
            ("The room is in an old vessel, a rumor in a visual. Super. Base.", "The room is in an old vessel, a rumor in a visual. Super. Base."),
            ("Cooper Netties and k8s", "Kubernetes and Kubernetes"),
            ("", ""),
        ] {
            #expect(DictationWord.correct(heard, with: words) == written)
        }
        #expect(DictationWord.correct("Romy", with: []) == "Romy")
        // Common words stay, also those that come near.
        #expect(DictationWord.correct("Clode runs in the cloud", with: [DictationWord(word: "Claude")]) == "Claude runs in the cloud")
        let long = Array(repeating: "Please tell Roomy that the site is on Versal again today", count: 14).joined(separator: ". ")
        let start = ContinuousClock.now
        _ = DictationWord.correct(long, with: words)
        print("154 words corrected in \(ContinuousClock.now - start)")
    }

    @Test func deleteTakesAWordOutOfTheDictionary() async throws {
        let (state, folder) = AppState.forTests()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Also one with no text, which the app before 1.9.20 could leave.
        state.dictation.words = ["Romi", "", "Supabase"].map { DictationWord(word: $0) }
        _ = NSApplication.shared
        let window = NSWindow(contentViewController: NSHostingController(rootView: DictionaryPage().environment(state)))
        window.setContentSize(CGSize(width: 700, height: 600))
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func all(_ view: NSView) -> [NSButton] { ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        // Only the borderless buttons are AppKit's.
        func deletes() -> [NSButton] {
            all(window.contentView!).sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
        }
        try await waitFor(deletes().count == 3)
        for (row, left) in [(1, ["Romi", "Supabase"]), (0, ["Supabase"]), (0, [])] {
            deletes()[row].performClick(nil)
            try await waitFor(state.dictation.words.map(\.word) == left && deletes().count == left.count)
        }
    }

    @Test func aRecordingBringsOnlyWrongTextsThatAreNoCommonWords() {
        #expect(Dictation.forms("romy", adding: ["Roomy.", "Romi", "Romey.", "romey", "Room", ""], for: "Romi") == "romy, Roomy, Romey")
    }

    @Test func theHistoryLosesWhatIsTooOld() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)/dictations.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let history = DictationHistory(file: file)
        history.add("First")
        history.add("Second")
        #expect(DictationHistory(file: file).entries.map(\.text) == ["Second", "First"])
        history.delete(history.entries[0].id)
        #expect(DictationHistory(file: file).entries.map(\.text) == ["First"])

        // While the app runs, and at its next start.
        let short = DictationHistory(file: file, life: 1)
        short.add("Third")
        #expect(short.entries.first?.text == "Third")
        try await waitFor(short.entries.isEmpty)
        #expect(DictationHistory(file: file).entries.isEmpty)
        history.add("Fourth")
        #expect(DictationHistory(file: file, life: 0).entries.isEmpty)
    }
}
