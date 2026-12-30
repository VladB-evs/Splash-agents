import AVFoundation
import FluidAudio
import Foundation
import Observation

/// A saved meeting: its two audio files lie beside `meeting.json` in a folder of its own.
struct Meeting: Codable, Identifiable, Equatable, Sendable {
    static let micFile = "mic.caf", systemFile = "system.caf", me = "me"

    struct Word: Codable, Equatable, Sendable {
        var text: String
        var start: Double
        var end: Double
        var speaker = ""
    }

    struct Turn: Identifiable, Equatable {
        let speaker: String
        let start: Double
        var end: Double
        var text: String
        var id: String { "\(speaker)-\(start)" }
    }

    var id = UUID()
    var date = Date.now
    var duration = 0.0
    /// The user's words, from the microphone.
    var mine: [Word] = []
    /// The other people's words: from the computer audio, or from the microphone where `room` is true.
    var others: [Word] = []
    /// Everyone was in the room, so the microphone heard all of them.
    var room = false
    /// Names the user gave, by speaker.
    var names: [String: String] = [:]
    var transcribed = false
    /// Whether the others were told apart.
    var separated = false
    var summary: String?
    /// The name the user gave the meeting.
    var customTitle: String?

    var title: String { customTitle ?? date.formatted(date: .abbreviated, time: .shortened) }

    /// The speakers, the user first and the others as they first talk.
    var speakers: [String] {
        var found = mine.isEmpty ? [] : [Self.me]
        for word in others where !found.contains(word.speaker) { found.append(word.speaker) }
        return found
    }

    func name(of speaker: String) -> String {
        names[speaker] ?? (speaker == Self.me ? "Me" : "Person \(speaker)")
    }

    /// Each side's words are joined into what one person says in one go, then both sides are put in time order.
    var turns: [Turn] {
        func join(_ words: [Word]) -> [Turn] {
            words.reduce(into: []) { turns, word in
                if var last = turns.last, last.speaker == word.speaker, word.start - last.end < 1.5 {
                    last.end = word.end
                    last.text += " " + word.text
                    turns[turns.count - 1] = last
                } else {
                    turns.append(Turn(speaker: word.speaker, start: word.start, end: word.end, text: word.text))
                }
            }
        }
        return (join(mine) + join(others)).sorted { $0.start < $1.start }
    }

    var transcript: String {
        turns.map { "[\(Self.clock($0.start))] \(name(of: $0.speaker)): \($0.text)" }.joined(separator: "\n")
    }

    static func clock(_ seconds: Double) -> String {
        Duration.seconds(Int(seconds)).formatted(.time(pattern: seconds < 3600 ? .minuteSecond : .hourMinuteSecond))
    }

    mutating func merge(_ speaker: String, into other: String) {
        guard speaker != other else { return }
        for index in mine.indices where mine[index].speaker == speaker { mine[index].speaker = other }
        for index in others.indices where others[index].speaker == speaker { others[index].speaker = other }
        // The user's words stay with the user's.
        if other == Self.me {
            mine = (mine + others.filter { $0.speaker == Self.me }).sorted { $0.start < $1.start }
            others.removeAll { $0.speaker == Self.me }
        } else if speaker == Self.me {
            others = (others + mine).sorted { $0.start < $1.start }
            mine = []
        }
        names[speaker] = nil
    }
}

/// Turns a meeting's audio into words with speakers. All of it runs on this Mac.
enum MeetingWork {
    struct Segment {
        let speaker: String
        let start: Double
        let end: Double
    }

    /// Transcribes both sides of the meeting in `meeting`'s folder.
    static func transcribe(_ meeting: Meeting, in folder: URL, models: URL) async throws -> Meeting {
        let speech = LocalSpeech(folder: models)
        try await speech.loadRecognizer()
        let micURL = folder.appending(path: Meeting.micFile), systemURL = folder.appending(path: Meeting.systemFile)
        var mic = try await speech.words(micURL)
        let system = try await speech.words(systemURL)
        var meeting = meeting
        // With no one on the computer's side, everyone was in the room.
        meeting.room = system.count < 3
        if meeting.room {
            meeting.mine = []
            meeting.others = mic + system
        } else {
            mic = withoutEcho(mic, of: system, mic: try samples(of: micURL), system: try samples(of: systemURL))
            meeting.mine = mic.map { var word = $0; word.speaker = Meeting.me; return word }
            meeting.others = system
        }
        for index in meeting.others.indices { meeting.others[index].speaker = "1" }
        meeting.names = [:]
        meeting.transcribed = true
        meeting.separated = false
        return meeting
    }

    /// Tells the other people apart; `people` fixes how many they are.
    static func separate(_ meeting: Meeting, in folder: URL, models: URL, people: Int?) async throws -> Meeting {
        var meeting = meeting
        guard !meeting.others.isEmpty else {
            meeting.separated = true
            return meeting
        }
        var config = OfflineDiarizerConfig.default
        config.clustering.numSpeakers = people
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: try await OfflineDiarizerModels.load(from: models.appending(path: "Models")))
        let result = try await manager.process(folder.appending(path: meeting.room ? Meeting.micFile : Meeting.systemFile))
        meeting.others = assign(meeting.others, to: result.segments.map {
            Segment(speaker: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
        })
        // The others have new numbers, so only the user's name stays.
        meeting.names = meeting.names.filter { $0.key == Meeting.me }
        meeting.separated = true
        return meeting
    }

    /// Gives each word to the speaker who talks most during it, else to the nearest, numbered as they first talk.
    static func assign(_ words: [Meeting.Word], to segments: [Segment]) -> [Meeting.Word] {
        var numbers: [String: String] = [:]
        return words.map { word in
            var word = word
            let middle = (word.start + word.end) / 2
            func overlap(_ segment: Segment) -> Double { min(word.end, segment.end) - max(word.start, segment.start) }
            func distance(_ segment: Segment) -> Double { max(segment.start - middle, middle - segment.end, 0) }
            var best = segments.max { overlap($0) < overlap($1) }
            if let found = best, overlap(found) <= 0 { best = segments.min { distance($0) < distance($1) } }
            guard let best else {
                word.speaker = "1"
                return word
            }
            let number = numbers[best.speaker] ?? "\(numbers.count + 1)"
            numbers[best.speaker] = number
            word.speaker = number
            return word
        }
    }

    /// Reads parts of a track from its file, as an hour of it is 230 MB. A part past an end is cut.
    private static func samples(of url: URL) throws -> (Range<Int>) -> [Float] {
        let file = try AVAudioFile(forReading: url)
        return { range in
            let range = range.clamped(to: 0..<Int(file.length))
            guard !range.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                                frameCapacity: AVAudioFrameCount(range.count)) else { return [] }
            file.framePosition = AVAudioFramePosition(range.lowerBound)
            guard (try? file.read(into: buffer, frameCount: buffer.frameCapacity)) != nil, let data = buffer.floatChannelData
            else { return [] }
            return Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
        }
    }

    /// Without headphones the microphone hears the others too. A phrase of the microphone's is theirs where
    /// the computer played the same words at that time, or where it is as loud and quiet as the computer was.
    static func withoutEcho(_ words: [Meeting.Word], of played: [Meeting.Word],
                            mic: (Range<Int>) -> [Float], system: (Range<Int>) -> [Float]) -> [Meeting.Word] {
        func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        func heard(_ word: Meeting.Word) -> Bool {
            played.contains { abs($0.start - word.start) < 1.5 && plain($0.text) == plain(word.text) }
        }
        var phrases: [[Meeting.Word]] = []
        for word in words {
            // A sentence at a time, so that the user's answer does not go with their question.
            if let last = phrases.last?.last, word.start - last.end < 0.8, !".?!".contains(last.text.last ?? " ") {
                phrases[phrases.count - 1].append(word)
            } else {
                phrases.append([word])
            }
        }
        return phrases.flatMap { phrase -> [Meeting.Word] in
            let matched = phrase.map(heard)
            let share = Double(matched.filter { $0 }.count) / Double(phrase.count)
            if share >= 0.6 || follows(mic, system, from: phrase[0].start, to: phrase[phrase.count - 1].end) { return [] }
            // A run of their words inside the user's phrase is theirs too.
            var kept: [Meeting.Word] = [], run: [Meeting.Word] = []
            for (word, theirs) in zip(phrase, matched) {
                if theirs {
                    run.append(word)
                } else {
                    if run.count < 4 { kept += run }
                    run = []
                    kept.append(word)
                }
            }
            if run.count < 4 { kept += run }
            return kept
        }
    }

    /// Whether the microphone's loudness rises and falls with the computer's, a little later.
    static func follows(_ mic: (Range<Int>) -> [Float], _ system: (Range<Int>) -> [Float], from: Double, to: Double) -> Bool {
        let step = MeetingTrack.rate / 50
        let first = Int(from * 50), count = Int(to * 50) - first
        // Under a second tells nothing.
        guard count >= 50, first >= 0 else { return false }
        // The loudness of the frames from `start`, 0 for those outside the track.
        func loudness(_ track: (Range<Int>) -> [Float], from start: Int, count: Int) -> [Float] {
            let before = max(0, -start)
            let samples = track(max(0, start) * step..<max(0, start + count) * step)
            return (0..<count).map { index in
                let at = (index - before) * step
                guard at >= 0, at + step <= samples.count else { return 0 }
                return (samples[at..<at + step].reduce(0) { $0 + $1 * $1 } / Float(step)).squareRoot()
            }
        }
        let heard = loudness(mic, from: first, count: count)
        // The room adds up to 400 ms.
        let around = loudness(system, from: first - 20, count: count + 25)
        return (-5...20).contains { lag in
            let played = Array(around[(20 - lag)..<(20 - lag + count)])
            let meanHeard = heard.reduce(0, +) / Float(count), meanPlayed = played.reduce(0, +) / Float(count)
            guard meanPlayed > 0.003 else { return false }
            var both: Float = 0, a: Float = 0, b: Float = 0
            for (x, y) in zip(heard, played) {
                both += (x - meanHeard) * (y - meanPlayed)
                a += (x - meanHeard) * (x - meanHeard)
                b += (y - meanPlayed) * (y - meanPlayed)
            }
            return a > 0 && b > 0 && both / (a * b).squareRoot() > 0.8
        }
    }
}

/// The saved meetings, the one being recorded and the work on them.
@MainActor @Observable
final class MeetingStore {
    static let summaryInstructions = """
        You write the notes of a meeting from its transcript. Write in the language of the meeting. \
        Use only what the transcript says. Answer with these four Markdown headings, in this order, and a list under each:
        ## Key points
        ## Decisions
        ## Action items
        (each as "- Owner: task"; write "No owner" where the transcript names none)
        ## Open questions
        Write "None" under a heading that has nothing.
        """

    private(set) var meetings: [Meeting] = []
    /// The meeting that records now.
    private(set) var recording: UUID?
    private(set) var starting = false
    /// What runs on a meeting now.
    private(set) var working: [UUID: String] = [:]
    private(set) var problem: String?
    /// The meeting whose page shows.
    var selection: UUID?
    private(set) var recorderProblem: String?
    @ObservationIgnored private var recorder: MeetingRecorder?
    @ObservationIgnored private let folder: URL
    /// Where the speech models are.
    @ObservationIgnored private let models: URL

    init(folder: URL, models: URL) {
        self.folder = folder
        self.models = models
        let folders = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        meetings = folders.compactMap {
            (try? Data(contentsOf: $0.appending(path: "meeting.json"))).flatMap { try? JSONDecoder().decode(Meeting.self, from: $0) }
        }.sorted { $0.date > $1.date }
        selection = meetings.first?.id
    }

    func meeting(_ id: UUID?) -> Meeting? { meetings.first { $0.id == id } }

    private func folder(of id: UUID) -> URL { folder.appending(path: id.uuidString) }

    private func save(_ meeting: Meeting) {
        guard let index = meetings.firstIndex(where: { $0.id == meeting.id }) else { return }
        meetings[index] = meeting
        write(meeting)
    }

    private func write(_ meeting: Meeting) {
        do {
            let file = folder(of: meeting.id).appending(path: "meeting.json")
            try JSONEncoder().encode(meeting).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            problem = "Splash can’t save the meeting: \(error.localizedDescription)"
        }
    }

    func record() {
        guard recording == nil, !starting else { return }
        starting = true
        problem = nil
        Task {
            defer { starting = false }
            let meeting = Meeting()
            do {
                try FileManager.default.createDirectory(at: folder(of: meeting.id), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let recorder = try await MeetingRecorder(folder: folder(of: meeting.id))
                recorder.changed = { [weak self, weak recorder] in self?.recorderProblem = recorder?.problem }
                recorderProblem = recorder.problem
                self.recorder = recorder
                meetings.insert(meeting, at: 0)
                write(meeting)
                recording = meeting.id
                selection = meeting.id
            } catch {
                try? FileManager.default.removeItem(at: folder(of: meeting.id))
                problem = error.localizedDescription
            }
        }
    }

    /// Ends the recording, and keeps it.
    func finish() {
        guard let id = recording else { return }
        recorder?.stop()
        recorder = nil
        recorderProblem = nil
        recording = nil
        guard var meeting = meeting(id) else { return }
        meeting.duration = Date.now.timeIntervalSince(meeting.date)
        save(meeting)
    }

    func stop() {
        guard let id = recording else { return }
        finish()
        process(id)
    }

    /// Transcribes the meeting and tells its speakers apart, as far as the models here allow.
    func process(_ id: UUID) {
        guard let meeting = meeting(id), working[id] == nil else { return }
        guard LocalSpeech.canTranscribe(in: models) else {
            problem = "Download the speech to text model, then click Transcribe."
            return
        }
        working[id] = "Transcribing…"
        problem = nil
        let folder = folder(of: id), models = models
        Task {
            defer { working[id] = nil }
            do {
                var done = try await MeetingWork.transcribe(meeting, in: folder, models: models)
                save(done)
                guard VoiceModels.separates(in: models) else { return }
                working[id] = "Separating speakers…"
                done = try await MeetingWork.separate(done, in: folder, models: models, people: nil)
                save(done)
            } catch {
                problem = "Splash can’t transcribe this meeting: \(error.localizedDescription)"
            }
        }
    }

    func separate(_ id: UUID, people: Int?) {
        guard let meeting = meeting(id), working[id] == nil else { return }
        working[id] = "Separating speakers…"
        problem = nil
        let folder = folder(of: id), models = models
        Task {
            defer { working[id] = nil }
            do {
                save(try await MeetingWork.separate(meeting, in: folder, models: models, people: people))
            } catch {
                problem = "Splash can’t separate the speakers: \(error.localizedDescription)"
            }
        }
    }

    func rename(_ speaker: String, in id: UUID, to name: String) {
        guard var meeting = meeting(id) else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        meeting.names[speaker] = name.isEmpty ? nil : name
        save(meeting)
    }

    /// An empty name gives the meeting its date again.
    func retitle(_ id: UUID, to title: String) {
        guard var meeting = meeting(id) else { return }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        meeting.customTitle = title.isEmpty ? nil : title
        save(meeting)
    }

    func merge(_ speaker: String, into other: String, in id: UUID) {
        guard var meeting = meeting(id) else { return }
        meeting.merge(speaker, into: other)
        save(meeting)
    }

    func delete(_ id: UUID) {
        guard recording != id, working[id] == nil else { return }
        try? FileManager.default.removeItem(at: folder(of: id))
        meetings.removeAll { $0.id == id }
        if selection == id { selection = meetings.first?.id }
    }

    /// Writes the meeting's notes with the model that runs.
    func summarize(_ id: UUID, with target: ChatTarget, files: URL) {
        guard let meeting = meeting(id), working[id] == nil else { return }
        working[id] = "Summarizing…"
        problem = nil
        var target = target
        target.instructions = Self.summaryInstructions
        target.tools = []
        Task {
            defer { working[id] = nil }
            do {
                let question = [ChatMessage(role: .user, text: meeting.transcript)]
                var summary = ""
                for try await delta in try await ChatClient.reply(to: question, with: target, files: files) {
                    summary += delta.text
                }
                guard var done = self.meeting(id) else { return }
                done.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                save(done)
            } catch {
                problem = "Splash can’t summarize this meeting: \(error.localizedDescription)"
            }
        }
    }

    // MARK: What agents read

    /// One line per meeting, the newest first.
    var list: String {
        meetings.filter { $0.id != recording }.map { meeting in
            let people = meeting.speakers.map(meeting.name(of:)).joined(separator: ", ")
            return "id \(meeting.id.uuidString.prefix(8)): \(meeting.title), \(meeting.date.formatted(date: .abbreviated, time: .shortened)), \(Meeting.clock(meeting.duration))"
                + (meeting.transcribed ? ", speakers: \(people)" : ", not transcribed")
                + (meeting.summary == nil ? "" : ", has a summary")
        }.joined(separator: "\n")
    }

    /// The summary and transcript of the meeting whose id starts with `id`, else of the last one,
    /// in parts that fit a tool's result.
    func text(of id: String, part: Int) -> (text: String, failed: Bool) {
        let saved = meetings.filter { $0.id != recording }
        guard let meeting = id.isEmpty ? saved.first : saved.first(where: { $0.id.uuidString.hasPrefix(id.uppercased()) })
        else { return ("There is no such meeting.", true) }
        guard meeting.transcribed else { return ("The meeting of \(meeting.title) is not transcribed yet.", true) }
        let whole = """
            Meeting of \(meeting.title), \(Meeting.clock(meeting.duration))

            Summary:
            \(meeting.summary ?? "No summary yet.")

            Transcript:
            \(meeting.transcript)
            """
        let size = 30_000, parts = max(1, (whole.count + size - 1) / size)
        guard (1...parts).contains(part) else { return ("This meeting has \(parts) parts.", true) }
        let text = String(whole.dropFirst((part - 1) * size).prefix(size))
        return (parts == 1 ? text : "\(text)\n[Part \(part) of \(parts).]", false)
    }
}
