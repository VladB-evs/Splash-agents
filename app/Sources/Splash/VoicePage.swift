import SwiftUI

/// Settings, "Voice": the models, the voice and how it speaks.
struct VoicePage: View {
    @Environment(AppState.self) private var state
    @State private var preview = VoicePreview()

    var body: some View {
        @Bindable var state = state
        let models = state.voiceModels
        let engine = VoiceEngine(voice: state.voiceName)
        Form {
            Section("In use now") {
                LabeledContent("Model", value: engine.name)
                LabeledContent("Voice", value: voiceTitle)
            }
            Section("1. Choose a model") {
                model(.kokoro, "Clear and fast, but no emotion. About 100 MB.", here: models.speaks,
                      downloading: VoiceModels.speaker) { models.downloadSpeaker() }
                model(.nano, "Laughs and sighs. Beta, about 750 MB.", here: models.hasNano,
                      downloading: LocalSpeech.nano) { models.downloadNano() }
                model(.phonon, "Fast, many voices, English only. About 100 MB.", here: !models.phononVoices.isEmpty,
                      downloading: VoiceModels.phonon) { models.downloadPhonon() }
                if let problem = preview.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
                if let problem = models.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
            }
            switch engine {
            case .kokoro:
                ForEach(VoiceModels.groups, id: \.title) { group in
                    Section("2. Choose a voice: \(group.title)") {
                        ForEach(group.voices) { voice in
                            LabeledContent(voice.name) {
                                if models.voices.contains(voice.id) {
                                    play(voice.id, name: voice.name)
                                    use(voice.id)
                                } else {
                                    action(voice.id, "Download") { models.download(voice: voice.id) }
                                        .disabled(!models.ready)
                                }
                            }
                        }
                    }
                }
            case .nano:
                Section("2. Choose a voice") {
                    LabeledContent("Chatterbox Nano has one built-in voice.") {
                        play(LocalSpeech.nano, name: "Nano")
                    }
                }
            case .phonon:
                Section("2. Choose a voice") {
                    ForEach(models.phononVoices, id: \.self) { name in
                        LabeledContent(name) {
                            play(LocalSpeech.phononVoice + name, name: name)
                            use(LocalSpeech.phononVoice + name)
                        }
                    }
                }
            }
            Section("Options") {
                if engine == .kokoro {
                    LabeledContent("Speed") {
                        Slider(value: $state.voiceSpeed, in: 0.8...1.6, step: 0.1)
                            .frame(maxWidth: 220)
                        Text("\(state.voiceSpeed.formatted(.number.precision(.fractionLength(1))))×").monospacedDigit()
                    }
                }
                Toggle(isOn: $state.voiceThinks) {
                    Text("Think before answering")
                    Text("Thinking can give better answers, but they start later.")
                }
                SpeechModelRow(title: "Speech to text", detail: "Parakeet, about 500 MB. Hears you with every model.",
                         here: models.hears, name: VoiceModels.recognizer) { models.downloadRecognizer() }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { models.look() }
        .onDisappear { preview.stop() }
    }

    private var voiceTitle: String {
        switch VoiceEngine(voice: state.voiceName) {
        case .kokoro: VoiceModels.Voice(id: state.voiceName).name
        case .nano: "Built-in"
        case .phonon: String(state.voiceName.dropFirst(LocalSpeech.phononVoice.count))
        }
    }

    /// One model's row: its download, then the button that picks it.
    private func model(_ engine: VoiceEngine, _ detail: String, here: Bool, downloading: String,
                       download: @escaping () -> Void) -> some View {
        LabeledContent {
            if !here {
                action(downloading, "Download", download)
            } else if VoiceEngine(voice: state.voiceName) == engine {
                Label("In use", systemImage: "checkmark").foregroundStyle(.tint)
            } else {
                Button("Use") {
                    state.voiceName = switch engine {
                    case .kokoro: state.kokoroVoice
                    case .nano: LocalSpeech.nano
                    case .phonon: state.phononVoice
                    }
                }
            }
        } label: {
            Text(engine.name)
            Text(detail)
        }
    }

    /// Says a sentence in `voice`; not during a voice chat, whose microphone would hear it.
    @ViewBuilder private func play(_ voice: String, name: String) -> some View {
        if preview.voice == voice {
            Button("Stop", systemImage: "stop.fill") { preview.stop() }
                .labelStyle(.iconOnly)
        } else {
            Button("Play \(name)", systemImage: "play.fill") {
                preview.play("Hi, I'm \(name). This is how I sound. How can I help you today?", voice: voice,
                             speech: state.speech, speed: Float(state.voiceSpeed))
            }
            .labelStyle(.iconOnly)
            .disabled(state.voice != nil || !state.voiceModels.ready)
        }
    }

    @ViewBuilder private func use(_ voice: String) -> some View {
        if state.voiceName == voice {
            Label("In use", systemImage: "checkmark").foregroundStyle(.tint)
        } else {
            Button("Use") { state.voiceName = voice }
        }
    }

    @ViewBuilder private func action(_ name: String, _ title: String, _ run: @escaping () -> Void) -> some View {
        if state.voiceModels.downloading.contains(name) {
            ProgressView().controlSize(.small).accessibilityLabel("Downloading")
        } else {
            Button(title, action: run)
        }
    }
}

/// One voice heard before it is chosen.
@MainActor @Observable
private final class VoicePreview {
    /// The voice that plays or loads now.
    private(set) var voice: String?
    private(set) var problem: String?
    @ObservationIgnored private let sound = DeviceSound()
    @ObservationIgnored private var task: Task<Void, Never>?

    func play(_ text: String, voice: String, speech: LocalSpeech, speed: Float) {
        stop()
        self.voice = voice
        problem = nil
        task = Task { [weak self, sound] in
            do {
                let samples = try await speech.synthesize(text, voice: voice, speed: speed)
                try Task.checkCancellation()
                try sound.openSpeaker()
                sound.play(samples)
                while sound.playing {
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch is CancellationError {
                return
            } catch {
                self?.problem = "The voice did not play: \(error.localizedDescription)"
            }
            self?.stop()
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if voice != nil { sound.stop() }
        voice = nil
    }
}

/// A model's row in the settings: what it is, and its one download.
struct SpeechModelRow: View {
    @Environment(AppState.self) private var state
    let title: String
    let detail: String
    let here: Bool
    /// As `VoiceModels.downloading` knows it.
    let name: String
    let download: () -> Void

    var body: some View {
        let models = state.voiceModels
        LabeledContent {
            if here {
                Label("Ready", systemImage: "checkmark").foregroundStyle(.tint)
            } else if models.downloading.contains(name) {
                if name == VoiceModels.cleaner || name == VoiceModels.searcher {
                    ProgressView(value: models.progress).frame(width: 120)
                    Text(models.progress.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("Downloading")
                }
            } else {
                Button("Download", action: download)
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }
}
