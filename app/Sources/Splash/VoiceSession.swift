import Foundation
import Observation

/// One voice chat: the user talks, the open chat's agent answers aloud, and they take turns.
@MainActor @Observable
final class VoiceSession {
    enum Phase: Equatable {
        case loading, listening, thinking, working, speaking
        case failed(String)
    }

    private(set) var phase = Phase.loading
    /// What loads now, since when, and how long the whole load took the last time.
    private(set) var loading = "Loading speech recognition…"
    private(set) var loadStart = Date.now
    private(set) var loadTakes: TimeInterval = 5
    static let greeting = "Hi! I'm ready when you are."
    /// The user's words of this turn, and the agent's so far.
    private(set) var heard = ""
    private(set) var said = ""
    /// Why the last turn got no answer.
    private(set) var note: String?
    private(set) var microphone: Float = 0
    /// While muted, the microphone's sound is dropped.
    private(set) var muted = false
    /// What the reply under way does now.
    private(set) var activity = "Getting the answer"
    /// The chat the turns go to, whichever is open; nil until a new one is kept.
    var conversation: UUID? { state.chats.conversations.contains { $0.id == chat } ? chat : nil }
    let agent: UUID?
    private var chat: UUID?
    /// The reply to the turn under way.
    @ObservationIgnored private var replyID: UUID?
    /// How loud the side that talks is, from 0 to 1.
    var level: Float { phase == .speaking ? sound.level : phase == .listening && !muted ? microphone : 0 }

    private static let chunk = 4096
    /// Chunks kept from before the voice was found, which holds its first sound.
    private static let lead = 2
    /// A turn of a minute is ended.
    private static let longest = 60 * 16_000

    @ObservationIgnored private unowned let state: AppState
    @ObservationIgnored private let speech: any Speech
    @ObservationIgnored private let sound: any SoundIO
    @ObservationIgnored private var listening: Task<Void, Never>?
    @ObservationIgnored private var answering: Task<Void, Never>?
    @ObservationIgnored private var pending: [Float] = []
    @ObservationIgnored private var before: [[Float]] = []
    /// Nil while the user is silent.
    @ObservationIgnored private var utterance: [Float]?
    @ObservationIgnored private var sinceWritten = 0

    /// The answer to what the user said before a pause, which is asked for at once and used if the turn ends there.
    private struct Guess {
        let words: String
        let target: ChatTarget
        let history: [ChatMessage]
        let begun: ChatClient.Begun
    }

    @ObservationIgnored private var guess: Guess?

    init(state: AppState, speech: any Speech, sound: any SoundIO) {
        self.state = state
        self.speech = speech
        self.sound = sound
        chat = state.chats.selection
        agent = state.chats.agent
    }

    private func dropGuess() {
        guess?.begun.cancel()
        guess = nil
    }

    private var history: [ChatMessage] { state.chats.conversations.first { $0.id == chat }?.messages ?? [] }

    /// Asks for the answer to `words` before the turn is surely over.
    private func begin(_ words: String) {
        dropGuess()
        guard !words.isEmpty, state.chats.streaming == nil, let target = state.voiceTarget(for: agent) else { return }
        let history = history, files = state.chats.attachments
        guess = Guess(words: words, target: target, history: history, begun: Task {
            try await ChatClient.reply(to: history + [ChatMessage(role: .user, text: words)], with: target, files: files)
        })
    }

    func toggleMute() {
        muted.toggle()
        dropGuess()
        // A turn half said is dropped.
        if utterance != nil { heard = "" }
        pending = []
        before = []
        utterance = nil
        microphone = 0
        Task { [speech] in await speech.forget() }
    }

    nonisolated static func loudness(_ samples: some Collection<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        let power = samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)
        return min(1, power.squareRoot() * 8)
    }

    func start() {
        let voice = state.voiceName, engine = VoiceEngine(voice: voice)
        let took = "voiceLoad.\(engine.name)"
        loadStart = .now
        // The model greets while the voice loads, and so has read the chat before the first turn.
        let target = state.chats.streaming == nil ? state.voiceTarget(for: agent) : nil
        let history = history, files = state.chats.attachments
        // Without an earlier load to go by: what a later load takes on an M5.
        loadTakes = state.defaults.object(forKey: took) as? Double ?? (engine == .kokoro ? 5 : 20)
        listening = Task { [weak self, speech, sound, speed = state.voiceSpeed] in
            do {
                async let hello = Self.hello(from: target, after: history, files: files)
                try await speech.load()
                guard !Task.isCancelled else { return }
                self?.loading = "Loading the \(engine.name) voice…"
                let words = await hello
                guard !Task.isCancelled else { return }
                // Making the greeting loads the model that speaks.
                let greeting = try await speech.synthesize(words, voice: voice, speed: Float(speed))
                guard !Task.isCancelled else { return }
                let microphone = try await sound.start()
                // Closed while the system asked for the microphone.
                guard !Task.isCancelled else { return sound.stop() }
                if let self {
                    state.defaults.set(Date.now.timeIntervalSince(loadStart), forKey: took)
                    greet(words, greeting)
                }
                for await samples in microphone {
                    guard !Task.isCancelled else { return }
                    try await self?.take(samples)
                }
            } catch {
                guard !Task.isCancelled else { return }
                sound.stop()
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// The model's own greeting, which the chat doesn't keep; `greeting` where it gives none.
    private static func hello(from target: ChatTarget?, after history: [ChatMessage], files: URL) async -> String {
        guard let target else { return greeting }
        let now = Date.now.formatted(.dateTime.weekday(.wide).hour().minute())
        let ask = "(The voice chat just started. It is \(now). Greet me in one short sentence that fits the time. Use no tool.)"
        var words = ""
        do {
            for try await delta in try await ChatClient.reply(to: history + [ChatMessage(role: .user, text: ask)],
                                                              with: target, files: files) {
                words += delta.text
            }
        } catch {
            return greeting
        }
        let spoken = VoiceText.spoken(words)
        return spoken.isEmpty ? greeting : spoken
    }

    /// Says that the user can talk; the microphone counts once it is said.
    private func greet(_ words: String, _ samples: [Float]) {
        said = VoiceText.untagged(words)
        phase = .speaking
        sound.play(samples)
        answering = Task { [weak self, sound] in
            do {
                while sound.playing {
                    try await Task.sleep(for: .milliseconds(80))
                }
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            answering = nil
            listen()
        }
    }

    /// Cuts the answer short and listens again.
    func interrupt() {
        guard answering != nil else { return }
        answering?.cancel()
        answering = nil
        // Another chat's reply, which this turn may wait for, goes on.
        if state.chats.reply?.message.id == replyID { state.chats.stop() }
        sound.silence()
        listen()
    }

    func end() {
        listening?.cancel()
        interrupt()
        sound.stop()
    }

    private func listen() {
        dropGuess()
        pending = []
        before = []
        utterance = nil
        phase = .listening
    }

    private func take(_ samples: [Float]) async throws {
        // Deaf while it answers, so that it doesn't hear itself.
        guard phase == .listening, !muted else { return }
        microphone = Self.loudness(samples)
        pending += samples
        while pending.count >= Self.chunk, phase == .listening, !muted {
            let chunk = Array(pending.prefix(Self.chunk))
            pending.removeFirst(Self.chunk)
            let event = try await speech.hear(chunk)
            guard !muted else { return }
            if utterance != nil {
                utterance! += chunk
                sinceWritten += 1
            } else if event == .started {
                utterance = before.flatMap { $0 } + chunk
                sinceWritten = 0
                heard = ""
                said = ""
                note = nil
            } else {
                before = Array((before + [chunk]).suffix(Self.lead))
            }
            guard let spoken = utterance else { continue }
            if event == .ended || spoken.count >= Self.longest {
                utterance = nil
                let words = if event == .ended, let guess { guess.words } else { try await speech.transcribe(spoken) }
                guard !Task.isCancelled, !muted else { return }
                await speech.forget()
                if words.isEmpty { continue }
                heard = words
                answer(words)
            } else if event == .resumed {
                dropGuess()
            } else if event == .paused {
                sinceWritten = 0
                let words = try await speech.transcribe(spoken)
                guard utterance != nil else { continue }
                heard = words
                begin(words)
            } else if sinceWritten >= 3 {
                // The words so far, about every 0.8 s.
                sinceWritten = 0
                let words = try await speech.transcribe(spoken)
                if utterance != nil { heard = words }
            }
        }
    }

    /// Sends `words` to the open chat and speaks the reply as it comes.
    func answer(_ words: String) {
        heard = words
        said = ""
        note = nil
        phase = .thinking
        answering = Task { [weak self] in
            do {
                try await self?.reply(to: words)
            } catch is CancellationError {
                return
            } catch {
                self?.note = error.localizedDescription
            }
            guard let self, !Task.isCancelled else { return }
            answering = nil
            await speech.forget()
            listen()
        }
    }

    private func reply(to words: String) async throws {
        let chats = state.chats
        activity = "Getting the answer"
        replyID = nil
        // A typed message's reply goes first.
        while chats.streaming != nil {
            try await Task.sleep(for: .milliseconds(80))
        }
        guard let target = state.voiceTarget(for: agent) else { throw VoiceFailure(errorDescription: "Start a model first.") }
        var refusal: String?
        let ready = guess.flatMap { $0.words == words && $0.target == target && $0.history == history ? $0.begun : nil }
        if ready == nil { dropGuess() }
        guess = nil
        chats.send(words, attachments: [], to: target, in: conversation, with: agent, begun: ready) { refusal = $0.reason }
        guard let reply = chats.reply else { return }
        let sent = reply.conversation, id = reply.message.id
        chat = sent
        replyID = id
        var steps = 0, offset = 0, asked = false
        while true {
            try Task.checkCancellation()
            let running = chats.reply.flatMap { $0.message.id == id ? $0.message : nil }
            guard let message = running
                ?? chats.conversations.first(where: { $0.id == sent })?.messages.first(where: { $0.id == id })
            else { break }
            let tool = message.steps?.last?.runs.first { $0.result == nil }
            activity = if let tool {
                tool.title
            } else if !message.text.isEmpty {
                "Writing the answer"
            } else if !message.reasoning.isEmpty {
                "Thinking"
            } else if let read = chats.reply?.live.read, read < 1 {
                "Reading the chat… \(Int(read * 100))%"
            } else {
                "Getting the answer"
            }
            var sentences: [String] = []
            // A round that called tools is whole: its words moved into its step.
            while steps < message.steps?.count ?? 0 {
                sentences += VoiceText.sentences(of: message.steps![steps].text, from: &offset, done: true)
                steps += 1
                offset = 0
                if said.isEmpty, sentences.isEmpty { sentences.append("One moment.") }
            }
            sentences += VoiceText.sentences(of: message.text, from: &offset, done: running == nil)
            if state.hub.approval != nil, !asked {
                sentences.append("I need your permission.")
            }
            asked = state.hub.approval != nil
            for sentence in sentences { try await say(sentence) }
            if running == nil {
                note = message.error
                break
            }
            if sentences.isEmpty, !sound.playing {
                phase = message.steps?.last?.runs.contains { $0.result == nil } == true ? .working : .thinking
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        if let refusal { throw VoiceFailure(errorDescription: refusal) }
        while sound.playing {
            try await Task.sleep(for: .milliseconds(80))
        }
        // The room's echo dies away before the microphone counts again.
        try await Task.sleep(for: .milliseconds(300))
    }

    private func say(_ sentence: String) async throws {
        let samples = try await speech.synthesize(sentence, voice: state.voiceName, speed: Float(state.voiceSpeed))
        try Task.checkCancellation()
        let shown = VoiceText.untagged(sentence)
        said += said.isEmpty ? shown : " " + shown
        phase = .speaking
        sound.play(samples)
    }
}
