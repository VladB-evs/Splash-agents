import SwiftUI

/// Settings, "Voice": the models, the voice and how it speaks.
struct VoicePage: View {
    @Environment(AppState.self) private var state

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
                    Text("Chatterbox Nano has one built-in voice.")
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
    }

    private var voiceTitle: String {
        switch VoiceEngine(voice: state.voiceName) {
        case .kokoro: VoiceModels.Voice(id: state.voiceName).name
        case .nano: "Built-in"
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
                    }
                }
            }
        } label: {
            Text(engine.name)
            Text(detail)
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
                if name == VoiceModels.cleaner {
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
