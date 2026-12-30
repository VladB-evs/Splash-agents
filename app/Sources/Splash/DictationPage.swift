import SwiftUI
import UniformTypeIdentifiers

/// Settings, "Dictation": the way to its settings and the dictionary, and below them what was dictated.
struct DictationPage: View {
    private enum Part: String {
        case settings = "Dictation Settings", dictionary = "Dictionary"
    }

    @Environment(AppState.self) private var state
    @State private var open: Part?

    var body: some View {
        if let open {
            VStack(spacing: 0) {
                ZStack {
                    Text(open.rawValue).font(.headline)
                    Button { self.open = nil } label: { Label("Dictation", systemImage: "chevron.left") }
                        .buttonStyle(HoverStyle())
                        .keyboardShortcut("[")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .frame(maxWidth: 640)
                switch open {
                case .settings: DictationSettings()
                case .dictionary: DictionaryPage()
                }
            }
        } else {
            home
        }
    }

    private var home: some View {
        let history = state.dictations
        return Form {
            Section {
                row(.settings, "The shortcut, the cleanup, the models and the style for each app.",
                    problem: state.dictation.problem)
                row(.dictionary, "Names and other words that dictation must write correctly.", problem: nil)
            }
            Section {
                if let problem = history.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                }
                if history.entries.isEmpty {
                    Text("No dictations in the last 24 hours.").foregroundStyle(.secondary)
                }
                ForEach(history.entries) { entry in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.text).textSelection(.enabled)
                            Text(Self.time(entry.date)).font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        CopyButton { NSPasteboard.put(entry.text) }
                            .help("Copy")
                            .accessibilityLabel("Copy")
                        Button { history.delete(entry.id) } label: { Image(systemName: "trash") }
                            .help("Delete")
                            .accessibilityLabel("Delete")
                    }
                    .buttonStyle(.borderless)
                }
            } header: {
                Text("Dictation History")
                Text("Kept on this Mac. Splash deletes each entry after 24 hours.")
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ part: Part, _ detail: String, problem: String?) -> some View {
        Button { open = part } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(part.rawValue)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private static func time(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(date) ? time : "Yesterday, \(time)"
    }
}

/// The words of the user's own. A window adds and changes them.
struct DictionaryPage: View {
    @Environment(AppState.self) private var state
    @State private var edited: WordSheet.Target?

    var body: some View {
        let dictation = state.dictation
        Form {
            Section {
                if dictation.words.isEmpty { Text("No words yet.").foregroundStyle(.secondary) }
                ForEach(dictation.words) { word in
                    let recorded = dictation.sounds[word.id] != nil
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(word.word)
                            Text(recorded ? "Splash knows how you say it" : "Not recorded").font(.callout).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button(recorded ? "Edit" : "Record") { edited = .init(word: word, records: !recorded) }
                        Button { dictation.delete(word.id) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .help("Delete")
                            .accessibilityLabel("Delete")
                    }
                }
                if let problem = dictation.soundProblem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                }
                Button("Add Word…") { edited = .init(word: nil, records: false) }
            } header: {
                Text("Your words")
                Text("Add a name or another word that dictation writes incorrectly, and say it 3 times. Splash then knows it by its sound.")
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $edited) { WordSheet(target: $0) }
    }
}

/// Adds a word to the dictionary or changes one: the user writes it, says it three times, and tries it in a sentence.
struct WordSheet: View {
    struct Target: Identifiable {
        let id = UUID()
        /// Nil for a new word.
        let word: DictationWord?
        /// Whether to record at once.
        let records: Bool
    }

    let target: Target
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var word = ""
    @State private var heard = ""
    @State private var takes: WordRecorder.Takes?
    @State private var writes = true

    private var name: String { word.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let recorder = state.dictation.recorder
        VStack(alignment: .leading, spacing: 16) {
            if writes {
                Text(target.word == nil ? "Add a word" : "Edit the word").font(.title3.bold())
                VStack(alignment: .leading, spacing: 6) {
                    Text("Write it as dictation must write it")
                    TextField("Word", text: $word, prompt: Text("For example, Romi"))
                }
                if target.word != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Also replace these texts, with commas between")
                        TextField("Also replace", text: $heard, prompt: Text("Optional"))
                    }
                }
            } else if let takes {
                Text("Now try it").font(.title3.bold())
                Text("Say a sentence with “\(name)”, then pause. You see what dictation writes.").foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 10) {
                    VoiceBars(level: recorder.level).frame(width: 26, height: 15)
                    Text(recorder.checked ?? (recorder.step == .checking ? "Listening…" : "The microphone is off."))
                        .foregroundStyle(recorder.checked == nil ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                if let problem = recorder.problem { Text(problem).font(.callout).foregroundStyle(.secondary) }
                let wrong = takes.heard.filter { DictationWord.letters($0) != DictationWord.letters(name) }
                if !wrong.isEmpty {
                    Text("Before, dictation wrote: \(wrong.joined(separator: " "))").font(.callout).foregroundStyle(.secondary)
                }
            } else {
                WordRecording(recorder: recorder)
            }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if writes {
                    Button("Save Without Recording", action: save).disabled(name.isEmpty)
                    Button("Record", action: record).keyboardShortcut(.defaultAction).disabled(name.isEmpty)
                } else {
                    if takes != nil || recorder.step == .off { Button("Record Again", action: record) }
                    if takes != nil { Button("Save", action: save).keyboardShortcut(.defaultAction) }
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 440)
        .onAppear {
            guard let target = target.word else { return }
            word = target.word
            heard = target.heard
            if self.target.records { record() }
        }
        .onDisappear { recorder.stop() }
    }

    private func record() {
        guard !name.isEmpty else { return }
        writes = false
        takes = nil
        state.dictation.record(name, checks: true) { takes = $0 }
    }

    private func save() {
        state.dictation.save(name, heard: Dictation.forms(heard, adding: takes?.heard ?? [], for: name),
                             recordings: takes?.sounds, as: target.word?.id)
        dismiss()
    }
}

/// The shortcut, the cleanup and what dictation needs.
private struct DictationSettings: View {
    @Environment(AppState.self) private var state
    @State private var monitor: Any?
    @State private var allowed = Paste.allowed
    /// Whether fn is down with no other key since, while a shortcut is chosen.
    @State private var functionDown = false

    var body: some View {
        @Bindable var dictation = state.dictation
        let models = state.voiceModels
        Form {
            Section {
                Toggle(isOn: $dictation.enabled) {
                    Text("Dictate in any app")
                    Text("\(dictation.holds ? "Hold the shortcut while you speak, then let go." : "Press the shortcut, speak, and press it again.") Splash pastes the words into the selected text field. Splash must be running.")
                }
                LabeledContent("Shortcut") {
                    Button(dictation.choosing ? "Press the new shortcut…" : dictation.shortcut.title) {
                        dictation.choosing ? stop() : choose()
                    }
                }
                Picker(selection: $dictation.holds) {
                    Text("Press to start and stop").tag(false)
                    Text("Hold to talk").tag(true)
                } label: {
                    Text("Shortcut mode")
                    if dictation.shortcut == .function {
                        Text("In System Settings, Keyboard, set “Press 🌐 key to” to “Do Nothing”.")
                    }
                }
                if let problem = dictation.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                }
                Toggle(isOn: $dictation.cleans) {
                    Text("Clean up the text")
                    Text("Corrects punctuation and mistakes on this Mac. “S1-mini” by “Superwhisper” does it, in English. Until it is downloaded, Apple’s model does.")
                }
            }
            Section("Models") {
                SpeechModelRow(title: "Speech to text", detail: "Parakeet, about 500 MB, from Hugging Face.",
                         here: models.hears, name: VoiceModels.recognizer) { models.downloadRecognizer() }
                SpeechModelRow(title: "Cleanup", detail: "“S1-mini” by “Superwhisper”, 484 MB, from Hugging Face.",
                         here: models.cleans, name: VoiceModels.cleaner) { models.downloadCleaner() }
                if let problem = models.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                }
            }
            Section {
                StyleRow(style: $dictation.others, removable: false)
                ForEach(dictation.styles) { style in
                    // By its id, not its place: a text field still reads the style just after it was removed.
                    StyleRow(style: Binding {
                        dictation.styles.first { $0.id == style.id } ?? style
                    } set: { new in
                        if let index = dictation.styles.firstIndex(where: { $0.id == style.id }) { dictation.styles[index] = new }
                    }, removable: true)
                }
                HStack {
                    Button("Add App…") { addApp() }
                    Button("Add Website") { dictation.styles.append(AppStyle(name: "New website", match: "")) }
                }
            } header: {
                Text("Writing style for each app")
                Text("Instructions of your own go to Apple’s model, which is slower. \(Cleanup.unavailable ?? "")")
            }
            Section("Needed") {
                LabeledContent {
                    if allowed {
                        Label("Allowed", systemImage: "checkmark").foregroundStyle(.tint)
                    } else {
                        Button("Open System Settings…") { Paste.openSettings() }
                    }
                } label: {
                    Text("Accessibility permission")
                    Text("Lets Splash paste into other apps. Turn on Splash in the list. If it is on already, remove it with −, then add it again.")
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { models.look() }
        .onDisappear { stop() }
        // The user allows it in System Settings, which tells the app nothing.
        .task {
            while !Task.isCancelled {
                if allowed != Paste.allowed {
                    allowed = Paste.allowed
                    state.dictation.register()
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(filePath: "/Applications")
        panel.allowedContentTypes = [.application]
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier else { return }
        state.dictation.styles.append(AppStyle(name: url.deletingPathExtension().lastPathComponent, match: id))
    }

    /// Takes the next shortcut pressed; Escape keeps the old one.
    private func choose() {
        let dictation = state.dictation
        dictation.choosing = true
        functionDown = false
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            // fn alone counts once it is let go with no other key between.
            if event.type == .flagsChanged {
                if event.keyCode == 63 {
                    if event.modifierFlags.contains(.function) {
                        functionDown = true
                    } else if functionDown {
                        dictation.shortcut = .function
                        stop()
                    }
                }
                return event
            }
            functionDown = false
            if event.keyCode == 53 {
                stop()
            } else if let shortcut = Shortcut(event) {
                dictation.shortcut = shortcut
                stop()
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if state.dictation.choosing { state.dictation.choosing = false }
    }
}

/// One rule: closed, its name and style; open, what it sets.
private struct StyleRow: View {
    @Environment(AppState.self) private var state
    @Binding var style: AppStyle
    let removable: Bool

    var body: some View {
        DisclosureGroup {
            if removable {
                TextField("Name", text: $style.name)
                TextField("App identifier or words in the window title", text: $style.match)
            }
            Picker("Style", selection: $style.styling) {
                ForEach(AppStyle.stylings, id: \.0) { Text($0.1).tag($0.0) }
            }
            Toggle("Email: greeting and sign-off", isOn: $style.email)
            Toggle("Lists", isOn: $style.lists)
            TextField("Your instructions", text: $style.instructions, prompt: Text("Write short, polite paragraphs"), axis: .vertical)
                .lineLimit(1...4)
            if removable {
                Button("Remove", role: .destructive) {
                    let id = style.id
                    state.dictation.styles.removeAll { $0.id == id }
                }
            }
        } label: {
            LabeledContent(style.name) {
                Text(AppStyle.stylings.first { $0.0 == style.styling }?.1 ?? "") + Text(style.email ? ", email" : "")
            }
        }
    }
}
