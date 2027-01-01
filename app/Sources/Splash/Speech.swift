import AVFoundation
import FluidAudio
import PhononTTS

/// What a voice chat needs of the speech models.
protocol Speech: Sendable {
    func load() async throws
    /// Whether the user started or stopped talking within `chunk`, 4096 samples at 16 kHz, or is quiet for a moment.
    func hear(_ chunk: [Float]) async throws -> SpeechEvent?
    /// Forgets what was heard.
    func forget() async
    func transcribe(_ samples: [Float]) async throws -> String
    /// `text` spoken, mono at 24 kHz.
    func synthesize(_ text: String, voice: String, speed: Float) async throws -> [Float]
}

enum SpeechEvent: Sendable { case started, paused, resumed, ended }

/// The microphone and the speaker.
@MainActor protocol SoundIO: AnyObject {
    /// The microphone, mono at 16 kHz.
    func start() async throws -> AsyncStream<[Float]>
    func play(_ samples: [Float])
    var playing: Bool { get }
    /// How loud the speaker is now, from 0 to 1.
    var level: Float { get }
    /// Drops what waits to play.
    func silence()
    func stop()
}

struct VoiceFailure: LocalizedError {
    let errorDescription: String?
}

/// The models that can speak. A voice's id tells which one it belongs to.
enum VoiceEngine: CaseIterable {
    case kokoro, nano, phonon

    init(voice: String) {
        self = voice == LocalSpeech.nano ? .nano : voice.hasPrefix(LocalSpeech.phononVoice) ? .phonon : .kokoro
    }

    var name: String {
        switch self {
        case .kokoro: "Kokoro"
        case .nano: "Chatterbox Nano"
        case .phonon: "Phonon"
        }
    }
}

/// Silero finds the user's turns, Parakeet writes them down and Kokoro speaks, all from `folder` on this Mac.
/// Each model loads as it is first needed, in a fraction of a second, and all go once none was used for `idle`:
/// the language model has better use for their memory.
actor LocalSpeech: Speech {
    static let voice = "af_heart"
    /// Chatterbox Nano's one voice, which also laughs and sighs.
    static let nano = "chatterbox_nano"
    /// Where FluidAudio keeps that model; it takes no other folder.
    static let nanoFolder = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".cache/fluidaudio/Models/chatterbox-nano")
    /// What the id of a Phonon voice starts with, before its name.
    static let phononVoice = "phonon:"
    /// Phonon's model and voices, within `folder`.
    static let phononFolder = "Models/phonon-31m-en"
    /// What one call to it takes, about ten seconds of speech.
    private static let longestPart = 140
    /// The silence that ends the user's turn.
    private static let turn = VadSegmentationConfig(minSilenceDuration: 0.9)
    private static let parakeet = "parakeet-tdt-0.6b-v3"
    private static let needed = ["silero-vad-coreml", parakeet, "kokoro-82m-coreml", "kokoro"]

    private let folder: URL
    private var vad: VadManager?
    private var heard = VadStreamState.initial()
    /// Whether the user is quiet within a turn, which may be its end.
    private var quiet = false
    private var recognizer = AsrManager()
    /// The words of the user's dictionary, which the recognizer then prefers.
    private var known: [CustomVocabularyTerm] = []
    private var kokoro: KokoroAneManager?
    private var expressive: ChatterboxNanoManager?
    private var phonon: Phonon?
    private var loading: Task<AsrModels, any Error>?
    /// Parakeet's parts, for the sound of the dictionary's recorded words.
    private var models: AsrModels?
    private let idle: Duration
    /// The calls under way, and what lets the models go after the last one.
    private var calls = 0
    private var release: Task<Void, Never>?

    init(folder: URL, idle: Duration = .seconds(120)) {
        self.folder = folder
        self.idle = idle
    }

    var holdsModels: Bool { loading != nil || vad != nil || kokoro != nil || expressive != nil || phonon != nil }

    private func begin() {
        calls += 1
        release?.cancel()
    }

    private func end() {
        calls -= 1
        guard calls == 0 else { return }
        release = Task { [idle] in
            try? await Task.sleep(for: idle)
            guard !Task.isCancelled, calls == 0 else { return }
            recognizer = AsrManager()
            loading = nil
            models = nil
            vad = nil
            kokoro = nil
            expressive = nil
            phonon = nil
        }
    }

    nonisolated static func missing(in folder: URL) -> [String] {
        needed.filter { !FileManager.default.fileExists(atPath: folder.appending(path: "Models/\($0)").path) }
    }

    nonisolated static var hasNano: Bool {
        ModelNames.ChatterboxNano.requiredModels.union(ModelNames.ChatterboxNano.auxFiles).allSatisfy {
            FileManager.default.fileExists(atPath: nanoFolder.appending(path: $0).path)
        }
    }

    /// Fetches the Nano model, and loads it.
    func loadNano() async throws {
        begin()
        defer { end() }
        if expressive != nil { return }
        let nano = ChatterboxNanoManager()
        try await nano.initialize()
        expressive = nano
    }

    private func loadPhonon() async throws -> Phonon {
        if let phonon { return phonon }
        let loaded = try await Phonon.load(models: folder.appending(path: Self.phononFolder), language: .english)
        phonon = loaded
        return loaded
    }

    /// Whether the model that writes speech down is here.
    nonisolated static func canTranscribe(in folder: URL) -> Bool {
        !missing(in: folder).contains(parakeet)
    }

    /// Loads that model alone, once; dictation needs no other.
    func loadRecognizer() async throws {
        begin()
        defer { end() }
        guard Self.canTranscribe(in: folder), !Self.missing(in: folder).contains("silero-vad-coreml") else {
            throw VoiceFailure(errorDescription: "Download the speech models in Settings, Dictation.")
        }
        if loading == nil {
            loading = Task { [recognizer, models = folder.appending(path: "Models/\(Self.parakeet)")] in
                let loaded = try await AsrModels.load(from: models, version: .v3)
                try await recognizer.loadModels(loaded)
                return loaded
            }
        }
        do {
            models = try await loading?.value
        } catch {
            loading = nil
            throw error
        }
        if vad == nil { vad = try await VadManager(modelDirectory: folder) }
    }

    func load() async throws {
        // FluidAudio would otherwise download what is missing, unasked.
        guard Self.missing(in: folder).isEmpty else {
            throw VoiceFailure(errorDescription: "Download the speech models in Settings, Voice.")
        }
        begin()
        defer { end() }
        heard = .initial()
        try await loadRecognizer()
        try await loadSpeaker()
    }

    /// Fetches what `folder` lacks to write speech down.
    func downloadRecognizer() async throws {
        vad = try await VadManager(modelDirectory: folder)
        _ = try await AsrModels.download(to: folder.appending(path: "Models/\(Self.parakeet)"), version: .v3)
    }

    /// Fetches what `folder` lacks to speak.
    func downloadSpeaker() async throws {
        try await loadSpeaker()
    }

    private func loadSpeaker() async throws {
        if kokoro != nil { return }
        let kokoro = KokoroAneManager(defaultVoice: Self.voice, directory: folder.appending(path: "Models"))
        try await kokoro.initialize()
        self.kokoro = kokoro
    }

    func hear(_ chunk: [Float]) async throws -> SpeechEvent? {
        begin()
        defer { end() }
        if vad == nil { try await loadRecognizer() }
        guard let vad else { return nil }
        let result = try await vad.processStreamingChunk(chunk, state: heard, config: Self.turn)
        heard = result.state
        if let event = result.event {
            quiet = false
            return event.kind == .speechStart ? .started : .ended
        }
        // Silero has seen where the turn may end, and waits for `turn` to be sure.
        let silent = result.state.tempEndSample != nil
        guard result.state.triggered, silent != quiet else { return nil }
        quiet = silent
        return silent ? .paused : .resumed
    }

    func forget() {
        heard = .initial()
        quiet = false
    }

    func know(_ words: [String]) {
        known = words.map { CustomVocabularyTerm(text: $0) }
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await written(samples).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `samples` written down, with each of `spoken` where it sounds like the user's recordings of it.
    func transcribe(_ samples: [Float], listeningFor spoken: [SpokenWord], names: Set<String>) async throws -> String {
        begin()
        defer { end() }
        let result = try await written(samples)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty, let models, let timings = result.tokenTimings else { return text }
        var places: [SpokenWord.Place] = []
        // Two seconds of each part are also in the next, so that no word is cut.
        let step = 160 * SpeechSound.step, frame = 0.08
        for start in stride(from: 0, to: samples.count, by: step) {
            try Task.checkCancellation()
            let end = min(start + SpeechSound.window, samples.count)
            // Without it, the text stays as written.
            guard let speech = try? models.sound(of: samples[start..<end]) else { return text }
            let offset = Double(start) / 16_000
            for word in spoken {
                places += SpeechSound.places(of: word.recordings, in: speech).map {
                    SpokenWord.Place(word: word, start: offset + Double($0.frames.lowerBound) * frame,
                                     end: offset + Double($0.frames.upperBound) * frame, distance: $0.distance)
                }
            }
            if end == samples.count { break }
        }
        return SpokenWord.write(buildWordTimings(from: timings), places: places, names: names) ?? text
    }

    /// How a word sounds that the user said alone; nil where it is too short or too long for one.
    func sound(of samples: [Float]) async throws -> SpeechSound? {
        begin()
        defer { end() }
        try await loadRecognizer()
        guard let models, samples.count <= SpeechSound.window, let spoken = SpeechSound.spoken(in: samples) else { return nil }
        let sound = try models.sound(of: samples)
        let frames = spoken.clamped(to: 0..<sound.count)
        return (3...25).contains(frames.count) ? sound[frames] : nil
    }

    private func written(_ samples: [Float]) async throws -> ASRResult {
        begin()
        defer { end() }
        try await loadRecognizer()
        await recognizer.setCustomVocabulary(known)
        // Parakeet takes no less than a second.
        let samples = samples + [Float](repeating: 0, count: max(0, 16_000 - samples.count))
        var state = try TdtDecoderState(decoderLayers: await recognizer.decoderLayerCount)
        return try await recognizer.transcribe(samples, decoderState: &state)
    }

    /// The words of the audio file, each with its time.
    func words(_ file: URL) async throws -> [Meeting.Word] {
        begin()
        defer { end() }
        try await loadRecognizer()
        // Parakeet takes no less than a second.
        guard try AVAudioFile(forReading: file).length >= 16_000 else { return [] }
        var state = try TdtDecoderState(decoderLayers: await recognizer.decoderLayerCount)
        let result = try await recognizer.transcribe(file, decoderState: &state)
        return buildWordTimings(from: result.tokenTimings ?? [])
            .map { Meeting.Word(text: $0.word, start: $0.startTime, end: $0.endTime) }
    }

    func synthesize(_ text: String, voice: String, speed: Float) async throws -> [Float] {
        begin()
        defer { end() }
        if voice == Self.nano {
            // Nano has no speed of its own.
            try await loadNano()
            var samples: [Float] = []
            for part in VoiceText.parts(of: text, upTo: Self.longestPart) {
                samples += try await expressive?.synthesize(text: part).samples ?? []
            }
            return samples
        }
        // Kokoro and Phonon would read a tag as a word.
        let text = VoiceText.untagged(text)
        guard !text.isEmpty else { return [] }
        if VoiceEngine(voice: voice) == .phonon {
            // Phonon has no speed of its own.
            let phonon = try await loadPhonon()
            let name = String(voice.dropFirst(Self.phononVoice.count))
            if phonon.voice != name { try await phonon.setVoice(name) }
            return try await phonon.synthesize(text)
        }
        try await loadSpeaker()
        guard let kokoro else { return [] }
        return try await kokoro.synthesizeDetailed(text: text, voice: voice, speed: speed).samples
    }
}

/// The default microphone and speaker.
@MainActor final class DeviceSound: SoundIO {
    private var input: AVAudioEngine?
    private var output: AVAudioEngine?
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var waiting = 0
    /// Grows with each `silence`, so that the dropped buffers' ends count for nothing.
    private var generation = 0
    private(set) var level: Float = 0

    var playing: Bool { waiting > 0 }

    func start() async throws -> AsyncStream<[Float]> {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw VoiceFailure(errorDescription: "Allow Splash in System Settings › Privacy & Security › Microphone.")
        }
        try openSpeaker()

        let input = AVAudioEngine()
        let heard = input.inputNode.outputFormat(forBus: 0)
        guard heard.sampleRate > 0, heard.channelCount > 0 else {
            throw VoiceFailure(errorDescription: "This Mac has no microphone to listen with.")
        }
        let (stream, continuation) = AsyncStream.makeStream(of: [Float].self)
        Self.capture(input.inputNode, into: continuation)
        try input.start()
        self.input = input
        return stream
    }

    /// The speaker alone, which needs no permission.
    func openSpeaker() throws {
        let output = AVAudioEngine()
        output.attach(player)
        output.connect(player, to: output.mainMixerNode, format: format)
        Self.meter(output.mainMixerNode) { [weak self] level in
            Task { @MainActor in self?.level = level }
        }
        try output.start()
        player.play()
        self.output = output
    }

    /// Outside the main actor: the taps run on the audio's thread.
    private nonisolated static func capture(_ node: AVAudioNode, into continuation: AsyncStream<[Float]>.Continuation) {
        let converter = AudioConverter()
        node.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            if let samples = try? converter.resampleBuffer(buffer) { continuation.yield(samples) }
        }
    }

    private nonisolated static func meter(_ node: AVAudioNode, _ report: @escaping @Sendable (Float) -> Void) {
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let samples = buffer.floatChannelData?[0] else { return }
            report(VoiceSession.loudness(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))))
        }
    }

    func play(_ samples: [Float]) {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        waiting += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self, generation] _ in
            Task { @MainActor in
                guard let self, generation == self.generation else { return }
                self.waiting -= 1
            }
        }
    }

    func silence() {
        generation += 1
        waiting = 0
        guard output != nil else { return }
        player.stop()
        player.play()
    }

    func stop() {
        silence()
        input?.inputNode.removeTap(onBus: 0)
        input?.stop()
        input = nil
        output?.mainMixerNode.removeTap(onBus: 0)
        player.stop()
        output?.stop()
        output = nil
    }
}
