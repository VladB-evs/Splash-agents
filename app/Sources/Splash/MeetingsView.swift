import SwiftUI

/// Record and the list of meetings: in the sidebar, or beside the meeting where the sidebar is minimized.
struct MeetingList: View {
    @Environment(AppState.self) private var state
    @State private var deletion: Meeting?

    var body: some View {
        let store = state.meetings
        VStack(spacing: 10) {
            Button {
                if store.recording == nil { store.record() } else { store.stop() }
            } label: {
                Label(store.recording == nil ? "Record" : "Stop", systemImage: store.recording == nil ? "record.circle" : "stop.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(store.starting)
            List(selection: Bindable(store).selection) {
                ForEach(store.meetings) { meeting in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(meeting.title).lineLimit(1)
                        if store.recording == meeting.id {
                            Text("Recording…").font(.caption).foregroundStyle(.red)
                        } else {
                            Text(store.working[meeting.id] ?? Meeting.clock(meeting.duration))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tag(meeting.id)
                    .contextMenu {
                        Button("Delete…", role: .destructive) { deletion = meeting }
                            .disabled(store.recording == meeting.id || store.working[meeting.id] != nil)
                    }
                }
            }
            .scrollContentBackground(.hidden)
        }
        .padding(10)
        .confirmationDialog("Delete this meeting?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { meeting in
            Button("Delete", role: .destructive) { store.delete(meeting.id) }
        } message: { _ in
            Text("The audio, the transcript and the summary are deleted. You cannot undo this.")
        }
    }
}

/// The meeting that the list has picked.
struct MeetingsView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let store = state.meetings
        HStack(spacing: 0) {
            if !state.showsSidebar {
                MeetingList().frame(width: 230)
                Hairline(.vertical)
            }
            VStack(alignment: .leading, spacing: 0) {
                if let problem = store.recorderProblem ?? store.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .textSelection(.enabled)
                        .padding(12)
                }
                models
                if let meeting = store.meeting(store.selection) {
                    MeetingPage(meeting: meeting).id(meeting.id)
                } else {
                    ContentUnavailableView("No Meetings", systemImage: "person.2.wave.2",
                                           description: Text("Click Record. Tell the people in the meeting that you record it."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear { state.voiceModels.look() }
    }

    /// The downloads that are still necessary.
    @ViewBuilder private var models: some View {
        let models = state.voiceModels
        if !models.hears || !models.separates {
            Form {
                if !models.hears {
                    SpeechModelRow(title: "Speech to text", detail: "Parakeet, about 500 MB, from Hugging Face.",
                                   here: false, name: VoiceModels.recognizer) { models.downloadRecognizer() }
                }
                if !models.separates {
                    SpeechModelRow(title: "Speaker separation", detail: "Pyannote and WeSpeaker, from Hugging Face.",
                                   here: false, name: VoiceModels.diarizer) { models.downloadDiarizer() }
                }
                if let problem = models.problem {
                    Text(problem)
                }
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MeetingPage: View {
    @Environment(AppState.self) private var state
    let meeting: Meeting
    private enum Tab { case transcript, summary }
    @State private var tab = Tab.transcript
    /// The name in a text field now: a speaker, or "" for the meeting's.
    @State private var editing: String?
    /// 0 lets Splash count.
    @State private var people = 0

    var body: some View {
        let store = state.meetings
        let working = store.working[meeting.id]
        let recording = store.recording == meeting.id
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header(busy: working != nil)
                if recording {
                    Label("Recording the microphone and the computer audio.", systemImage: "waveform")
                        .foregroundStyle(.secondary)
                } else if let working {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(working)
                    }
                } else if !meeting.transcribed {
                    Button("Transcribe") { store.process(meeting.id) }
                        .disabled(!state.voiceModels.hears)
                }
                if meeting.transcribed {
                    speakers(busy: working != nil)
                    Segments(selected: tab, height: 28, pick: { tab = $0 }, segments: [
                        .init(title: "Transcript", value: .transcript),
                        .init(title: "Summary", value: .summary),
                    ])
                    .frame(maxWidth: .infinity)
                    switch tab {
                    case .transcript: transcript
                    case .summary: summary(busy: working != nil)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func header(busy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                EditableName(shown: meeting.title, value: meeting.customTitle ?? "", id: "", editing: $editing) {
                    state.meetings.retitle(meeting.id, to: $0)
                }
                .font(.title.weight(.bold))
                if editing != "" {
                    Button { editing = "" } label: { Image(systemName: "pencil") }
                        .buttonStyle(HoverStyle())
                        .help("Rename Meeting")
                        .accessibilityLabel("Rename Meeting")
                }
            }
            // The work on a meeting saves over a new name.
            .disabled(busy)
            if store.recording != meeting.id {
                Text("\(meeting.date.formatted(date: .long, time: .shortened)) · \(Meeting.clock(meeting.duration))")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var store: MeetingStore { state.meetings }

    /// One colour for each speaker, the same in the list and the transcript.
    private func color(of speaker: String) -> Color {
        let colors: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .indigo, .brown]
        return colors[(meeting.speakers.firstIndex(of: speaker) ?? 0) % colors.count]
    }

    private func speakers(busy: Bool) -> some View {
        let speakers = meeting.speakers
        return VStack(alignment: .leading, spacing: 10) {
            Text("Speakers").font(.headline)
            if meeting.room, !meeting.others.isEmpty {
                Text("The computer played no speech. All speakers come from the microphone.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if speakers.isEmpty {
                Text("No speech was heard.").foregroundStyle(.secondary)
            }
            GroupedSection {
                ForEach(speakers, id: \.self) { speaker in
                    HStack(spacing: 10) {
                        Text(meeting.name(of: speaker).prefix(1).uppercased())
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(color(of: speaker).gradient, in: .circle)
                            .accessibilityHidden(true)
                        EditableName(shown: meeting.name(of: speaker), value: meeting.names[speaker] ?? "",
                                     id: speaker, editing: $editing) {
                            store.rename(speaker, in: meeting.id, to: $0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Menu {
                            Button("Rename") { editing = speaker }
                            Menu("Merge Into") {
                                ForEach(speakers.filter { $0 != speaker }, id: \.self) { other in
                                    Button(meeting.name(of: other)) { store.merge(speaker, into: other, in: meeting.id) }
                                }
                            }
                            .disabled(speakers.count < 2)
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(.rect)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Options for \(meeting.name(of: speaker))")
                    }
                }
            }
            HStack(spacing: 8) {
                Picker(meeting.room ? "Number of people" : "Number of other people", selection: $people) {
                    Text("Automatic").tag(0)
                    ForEach(1...10, id: \.self) { Text("\($0)").tag($0) }
                }
                .fixedSize()
                Button("Separate Again") { store.separate(meeting.id, people: people == 0 ? nil : people) }
                    .disabled(!state.voiceModels.separates || meeting.others.isEmpty)
                    .help("Separates the speakers again. The names of the other speakers are removed.")
            }
            .controlSize(.small)
        }
        .disabled(busy)
    }

    @ViewBuilder private func summary(busy: Bool) -> some View {
        let ready = state.server.phase == .ready
        let create = Button(meeting.summary == nil ? "Create Summary" : "Summarize Again") { state.summarize(meeting.id) }
            .disabled(busy || meeting.turns.isEmpty || !ready)
        if let summary = meeting.summary {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(summary.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                    if line.hasPrefix("#") {
                        Text(line.drop { $0 == "#" || $0 == " " }).font(.headline).padding(.top, 8)
                    } else {
                        Text(LocalizedStringKey(String(line)))
                    }
                }
            }
            .textSelection(.enabled)
            create
        } else {
            VStack(spacing: 10) {
                Text("No summary yet.").foregroundStyle(.secondary)
                create.buttonStyle(.borderedProminent).controlSize(.large)
                if !ready {
                    Text("Start a model first.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        }
    }

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button("Copy", systemImage: "doc.on.doc") { NSPasteboard.put(meeting.transcript) }
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .trailing)
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(meeting.turns) { turn in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(meeting.name(of: turn.speaker))
                                .font(.callout.weight(.semibold)).foregroundStyle(color(of: turn.speaker))
                            Text(Meeting.clock(turn.start))
                                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                        }
                        Text(turn.text).textSelection(.enabled)
                    }
                }
            }
        }
    }
}

/// A name that turns into a text field on a click. Return or a click elsewhere keeps it; Escape does not.
private struct EditableName: View {
    let shown: String
    /// The name the user gave, or empty.
    let value: String
    let id: String
    @Binding var editing: String?
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        if editing == id {
            TextField(shown, text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onAppear {
                    text = value
                    focused = true
                }
                .onSubmit { end(keep: true) }
                .onExitCommand { end(keep: false) }
                .onChange(of: focused) { _, now in if !now { end(keep: true) } }
        } else {
            Button(shown) { editing = id }
                .buttonStyle(.plain)
                .help("Click to Rename")
        }
    }

    private func end(keep: Bool) {
        guard editing == id else { return }
        if keep { commit(text) }
        editing = nil
    }
}
