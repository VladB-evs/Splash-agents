import SwiftUI

extension AppState {
    /// What the card asks about: nothing until the reply ends, so that all of it shows at once.
    var memoryOffers: [Memory.Suggestion] { chats.answering ? [] : hub.memory.suggestions }
}

/// Asks which of the things an agent noticed about the user to save.
struct MemoryCard: View {
    @Environment(AppState.self) private var state
    @State private var edited: [UUID: String] = [:]
    @State private var skipped: Set<UUID> = []

    var body: some View {
        let offers = state.memoryOffers
        let chosen = offers.count { !skipped.contains($0.id) }
        VStack(alignment: .leading, spacing: 8) {
            Text("Remember this?")
                .font(.callout.weight(.medium))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(offers) { row($0) }
                }
                .padding(2)
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            if let problem = state.hub.memory.problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Button("Not Now") { decide(offers, save: false) }
                Spacer()
                Button(offers.count == 1 ? "Add to Memory" : "Add \(chosen) to Memory") { decide(offers, save: true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(chosen == 0)
            }
            .buttonStyle(.bordered)
            Divider()
        }
    }

    private func row(_ suggestion: Memory.Suggestion) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Toggle("Add \(suggestion.text)", isOn: Binding(
                get: { !skipped.contains(suggestion.id) },
                set: { if $0 { skipped.remove(suggestion.id) } else { skipped.insert(suggestion.id) } }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 2) {
                TextField("Memory", text: Binding(get: { text(of: suggestion) }, set: { edited[suggestion.id] = $0 }),
                          axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                Text(suggestion.until.map { "\(suggestion.category) · until \($0)" } ?? suggestion.category)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func text(of suggestion: Memory.Suggestion) -> String { edited[suggestion.id] ?? suggestion.text }

    private func decide(_ offers: [Memory.Suggestion], save: Bool) {
        for offer in offers {
            state.hub.memory.decide(offer.id, save: save && !skipped.contains(offer.id) ? text(of: offer) : nil)
        }
    }
}

/// Settings, "Memory": the file itself, to read and edit.
struct MemoryPage: View {
    @Environment(AppState.self) private var state
    @State private var draft = ""

    var body: some View {
        let memory = state.hub.memory
        VStack(alignment: .leading, spacing: 10) {
            Text("Memory").font(.title2.weight(.semibold))
            Text("""
                About me and Short-term go with every message. The agent reads the other categories when it needs them. \
                A “## ” line starts a category. A line that ends with (until 2027-03-10) is removed after that day.
                """)
                .font(.callout)
                .foregroundStyle(.secondary)
            TextEditor(text: $draft)
                .font(.system(size: 13, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(.fill.quaternary, in: .rect(cornerRadius: 10))
            if let problem = memory.problem { Text(problem).foregroundStyle(.red) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([memory.file]) }
            Divider()
            SpeechModelRow(title: "Search past chats by meaning",
                           detail: "Qwen3-Embedding, about 640 MB. Without it, the search goes by words.",
                           here: state.voiceModels.searches, name: VoiceModels.searcher) { state.voiceModels.downloadSearcher() }
        }
        .padding(20)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            draft = memory.text
            state.voiceModels.look()
        }
        .onChange(of: memory.revision) { draft = memory.text }
        // Edited in another app meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            draft = memory.text
        }
        .onChange(of: draft) {
            if draft != memory.text { memory.write(draft) }
        }
    }
}
