import AppKit
import Carbon.HIToolbox
import Observation

/// A global shortcut: the key's code, Carbon's modifiers and how it is shown.
struct Shortcut: Equatable {
    var key: Int
    var modifiers: Int
    var title: String

    /// ⌃⌥D.
    static let standard = Shortcut(key: kVK_ANSI_D, modifiers: controlKey | optionKey, title: "⌃⌥D")

    /// The fn key alone, which Carbon cannot register.
    static let function = Shortcut(key: kVK_Function, modifiers: 0, title: "fn")

    /// The shortcut `event` presses; nil for a plain key, which typing would set off.
    init?(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let function = event.modifierFlags.contains(.function) && event.specialKey != nil
        guard !flags.isDisjoint(with: [.command, .control, .option]) || function else { return nil }
        let marks: [(NSEvent.ModifierFlags, Int, String)] = [
            (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘"),
        ]
        let held = marks.filter { flags.contains($0.0) }
        let name: String
        if Int(event.keyCode) == kVK_Space {
            name = "Space"
        } else if let special = event.specialKey, (NSEvent.SpecialKey.f1.rawValue...NSEvent.SpecialKey.f35.rawValue).contains(special.rawValue) {
            name = "F\(special.rawValue - NSEvent.SpecialKey.f1.rawValue + 1)"
        } else {
            name = event.charactersIgnoringModifiers?.uppercased() ?? "Key \(event.keyCode)"
        }
        self.init(key: Int(event.keyCode), modifiers: held.reduce(0) { $0 | $1.1 }, title: held.map(\.2).joined() + name)
    }

    init(key: Int, modifiers: Int, title: String) {
        self.key = key
        self.modifiers = modifiers
        self.title = title
    }
}

/// Carbon's global hot keys, which need no permission.
@MainActor
private final class HotKeys {
    private var keys: [UInt32: EventHotKeyRef] = [:]
    private var actions: [UInt32: (Bool) -> Void] = [:]
    private var installed = false

    /// Whether the system gave `id` the shortcut: not where another app holds it. `action` hears
    /// the press as true and the release as false.
    @discardableResult
    func set(_ id: UInt32, key: Int, modifiers: Int, action: @escaping (Bool) -> Void) -> Bool {
        install()
        remove(id)
        var ref: EventHotKeyRef?
        let name = EventHotKeyID(signature: 0x53504C48, id: id)
        guard RegisterEventHotKey(UInt32(key), UInt32(modifiers), name, GetApplicationEventTarget(), 0, &ref) == noErr, let ref
        else { return false }
        keys[id] = ref
        actions[id] = action
        return true
    }

    func remove(_ id: UInt32) {
        if let ref = keys.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        actions[id] = nil
    }

    private func install() {
        guard !installed else { return }
        installed = true
        var kinds = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var name = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &name)
            let id = name.id
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            // Carbon calls on the main thread.
            MainActor.assumeIsolated {
                Unmanaged<HotKeys>.fromOpaque(context!).takeUnretainedValue().actions[id]?(down)
            }
            return noErr
        }, 2, &kinds, Unmanaged.passUnretained(self).toOpaque(), nil)
    }
}

/// Dictation in any app: the shortcut starts it and, pressed again or let go, pastes the words.
@MainActor @Observable
final class Dictation {
    enum Phase: Equatable {
        case idle, listening, writing, cleaning
        /// The words that reached no text field, and why.
        case unpasted(String, reason: String)
        /// The user corrected a word, which may go into the dictionary.
        case suggesting(WordCorrection)
        /// The user records a word of the dictionary.
        case recording
        case failed(String)
    }

    private(set) var phase = Phase.idle
    /// The words so far.
    private(set) var heard = ""
    private(set) var level: Float = 0
    /// Why the shortcut does not work.
    private(set) var problem: String?

    var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Preference.dictation)
            if !enabled { cancel() }
            register()
        }
    }

    var cleans: Bool {
        didSet { defaults.set(cleans, forKey: Preference.dictationCleanup) }
    }

    /// How the text is written in the apps and websites named, and in the others.
    var styles: [AppStyle] {
        didSet { defaults.set(try? PropertyListEncoder().encode(styles), forKey: Preference.dictationStyles) }
    }

    var others: AppStyle {
        didSet { defaults.set(try? PropertyListEncoder().encode(others), forKey: Preference.dictationOthers) }
    }

    /// The dictionary: names and other words to write as the user does.
    var words: [DictationWord] {
        didSet {
            defaults.set(try? PropertyListEncoder().encode(words), forKey: Preference.dictationWords)
            let kept = sounds.filter { sound in words.contains { $0.id == sound.key } }
            if kept.count < sounds.count { sounds = kept }
        }
    }

    /// The user's recordings of the dictionary's words.
    private(set) var sounds: [UUID: [SpeechSound]] {
        didSet {
            do {
                try FileManager.default.createDirectory(at: soundFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try encoder.encode(sounds).write(to: soundFile, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: soundFile.path)
                soundProblem = nil
            } catch {
                soundProblem = "Splash can’t save the recordings: \(error.localizedDescription)"
            }
        }
    }

    private(set) var soundProblem: String?
    let recorder = WordRecorder()

    /// The corrected words that the user wants no question about.
    @ObservationIgnored private var ignored: [String] {
        didSet { defaults.set(ignored, forKey: Preference.dictationIgnored) }
    }

    /// Whether the shortcut is held while the user speaks, rather than pressed to start and stop.
    var holds: Bool {
        didSet { defaults.set(holds, forKey: Preference.dictationHolds) }
    }

    var shortcut: Shortcut {
        didSet {
            defaults.set([String(shortcut.key), String(shortcut.modifiers), shortcut.title], forKey: Preference.dictationShortcut)
            register()
        }
    }

    /// While the settings wait for a new shortcut, the old one is let through.
    var choosing = false {
        didSet { register() }
    }

    private static let toggleKey: UInt32 = 1, cancelKey: UInt32 = 2
    /// The seconds the user has to copy words that were not pasted.
    static let copyTime = 15.0
    /// The samples Silero takes at a time, and the longest sentence of the live text.
    private static let chunk = 4096, window = 14 * 16_000
    /// Ten minutes end a dictation.
    private static let longest = 10 * 60 * 16_000

    @ObservationIgnored private unowned let state: AppState
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let soundFile: URL
    @ObservationIgnored private let keys = HotKeys()
    @ObservationIgnored private lazy var panel = DictationPanel(self)
    private var speech: LocalSpeech { state.speech }
    @ObservationIgnored private lazy var cleaner = S1Mini(file: S1Mini.file(in: state.voiceModels.folder))
    @ObservationIgnored private var sound: DeviceSound?
    @ObservationIgnored private var samples: [Float] = []
    /// The samples searched for a voice, and where it starts; nil while there is none.
    @ObservationIgnored private var scanned = 0
    @ObservationIgnored private var spoke: Int?
    @ObservationIgnored private var recording: Task<Void, Never>?
    @ObservationIgnored private var previews: Task<Void, Never>?
    @ObservationIgnored private var finishing: Task<Void, Never>?
    /// Closes the words that were not pasted, at `deadline`.
    @ObservationIgnored private var expiry: Task<Void, Never>?
    /// Looks for a word that the user corrects after the paste.
    @ObservationIgnored private var watching: Task<Void, Never>?
    private(set) var deadline = Date.distantPast
    @ObservationIgnored private var pressed = Date.distantPast
    /// Watch for the fn key, whether it is down, and whether it is down alone.
    @ObservationIgnored private var monitors: [Any] = []
    @ObservationIgnored private var functionDown = false
    @ObservationIgnored private var functionAlone = false
    @ObservationIgnored private let startSound = Dictation.cue("dictation-start")
    @ObservationIgnored private let stopSound = Dictation.cue("dictation-stop")

    /// The general agent, whose face the panel shows.
    var agent: AgentProfile { state.hub.agent(nil) }
    /// Set by `activate`: a test's app registers no shortcut.
    @ObservationIgnored private var active = false

    init(state: AppState, defaults: UserDefaults) {
        self.state = state
        self.defaults = defaults
        enabled = defaults.object(forKey: Preference.dictation) as? Bool ?? true
        cleans = defaults.object(forKey: Preference.dictationCleanup) as? Bool ?? true
        styles = defaults.data(forKey: Preference.dictationStyles)
            .flatMap { try? PropertyListDecoder().decode([AppStyle].self, from: $0) } ?? AppStyle.standard
        others = defaults.data(forKey: Preference.dictationOthers)
            .flatMap { try? PropertyListDecoder().decode(AppStyle.self, from: $0) } ?? .others
        words = defaults.data(forKey: Preference.dictationWords)
            .flatMap { try? PropertyListDecoder().decode([DictationWord].self, from: $0) }?.filter { !$0.word.isEmpty } ?? []
        ignored = defaults.stringArray(forKey: Preference.dictationIgnored) ?? []
        soundFile = state.voiceModels.folder.deletingLastPathComponent().appending(path: "word-sounds.plist")
        sounds = (try? PropertyListDecoder().decode([UUID: [SpeechSound]].self, from: Data(contentsOf: soundFile))) ?? [:]
        holds = defaults.bool(forKey: Preference.dictationHolds)
        let kept = defaults.stringArray(forKey: Preference.dictationShortcut) ?? []
        shortcut = kept.count == 3
            ? Int(kept[0]).flatMap { key in Int(kept[1]).map { Shortcut(key: key, modifiers: $0, title: kept[2]) } } ?? .standard
            : .standard
    }

    /// Registers the shortcut.
    func activate() {
        active = true
        register()
        prepare()
    }

    /// Loads the model now, so that the first dictation does not wait for it.
    private func prepare() {
        guard enabled, LocalSpeech.canTranscribe(in: state.voiceModels.folder) else { return }
        loadCleaner()
        Task { [speech] in
            try? await speech.loadRecognizer()
            // The first run of a model is its slowest.
            _ = try? await speech.transcribe([])
        }
    }

    /// Whether "S1-mini" is downloaded.
    private var hasCleaner: Bool { FileManager.default.fileExists(atPath: S1Mini.file(in: state.voiceModels.folder).path) }

    private func loadCleaner() {
        guard cleans, hasCleaner else { return }
        Task { [cleaner] in try? await cleaner.load() }
    }

    /// Registers the shortcut again, as after the Accessibility permission came, which fn needs.
    func register() {
        guard active else { return }
        problem = nil
        keys.remove(Self.toggleKey)
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        functionDown = false
        guard enabled, !choosing else { return }
        if shortcut == .function {
            watchFunction()
        } else if !keys.set(Self.toggleKey, key: shortcut.key, modifiers: shortcut.modifiers, action: { [weak self] down in
            if down { self?.press() } else { self?.release() }
        }) {
            problem = "Another app uses \(shortcut.title). Choose a different shortcut."
        }
    }

    private func watchFunction() {
        if !Paste.allowed { problem = "The fn key needs the Accessibility permission." }
        let handle: (NSEvent) -> Void = { [weak self] event in
            let changed = event.type == .flagsChanged
            let key = Int(event.keyCode)
            let flags = event.modifierFlags
            MainActor.assumeIsolated { self?.function(changed: changed, key: key, flags: flags) }
        }
        // One hears the other apps, the other Splash itself.
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown], handler: handle)
        let local = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { event in
            handle(event)
            return event
        }
        monitors = [global, local].compactMap { $0 }
    }

    private func function(changed: Bool, key: Int, flags: NSEvent.ModifierFlags) {
        if changed, key == kVK_Function {
            if flags.contains(.function) {
                functionDown = true
                functionAlone = flags.isDisjoint(with: [.command, .control, .option, .shift])
                if holds, functionAlone { press() }
            } else if functionDown {
                functionDown = false
                if functionAlone { if holds { release() } else { toggle() } }
            }
        } else if functionDown, functionAlone {
            // fn with another key is that key's shortcut, not dictation's.
            functionAlone = false
            if holds, phase == .listening { cancel() }
        }
    }

    private func press() {
        pressed = Date()
        if !holds || phase != .listening { toggle() }
    }

    private func release() {
        guard holds, phase == .listening else { return }
        // A tap holds no words.
        if Date().timeIntervalSince(pressed) < 0.3 { cancel() } else { finish() }
    }

    func toggle() {
        switch phase {
        case .idle, .unpasted, .failed, .suggesting, .recording: start()
        case .listening: finish()
        case .writing, .cleaning: break
        }
    }

    /// Drops the dictation, or closes what the panel shows.
    func cancel() {
        if phase == .listening { play(stopSound) }
        expiry?.cancel()
        recording?.cancel()
        previews?.cancel()
        finishing?.cancel()
        watching?.cancel()
        recorder.stop()
        stopRecording()
        keys.remove(Self.cancelKey)
        phase = .idle
        panel.hide()
    }

    private func start() {
        expiry?.cancel()
        watching?.cancel()
        recorder.stop()
        heard = ""
        samples = []
        scanned = 0
        spoke = nil
        level = 0
        panel.show()
        guard state.voice == nil else { return fail("End the voice chat first.") }
        guard LocalSpeech.canTranscribe(in: state.voiceModels.folder) else {
            return fail("Download the speech models in Splash, Settings, Dictation.")
        }
        // Asked for now, so that the system's question does not come at the paste.
        Paste.askForAccess()
        Paste.wake()
        if cleans {
            loadCleaner()
            if !hasCleaner || !AppStyle.current(styles, others: others).instructions.isEmpty { Cleanup.prepare() }
        }
        phase = .listening
        play(startSound)
        keys.set(Self.cancelKey, key: kVK_Escape, modifiers: 0) { [weak self] down in
            if down { self?.cancel() }
        }
        let sound = DeviceSound()
        self.sound = sound
        recording = Task { [weak self] in
            do {
                let microphone = try await sound.start()
                // Stopped while the system asked for the microphone.
                guard !Task.isCancelled else { return sound.stop() }
                for await chunk in microphone {
                    guard !Task.isCancelled, let self else { return }
                    samples += chunk
                    level = VoiceSession.loudness(chunk)
                    if samples.count >= Self.longest { finish() }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(error.localizedDescription)
            }
        }
        // The microphone is open while the model loads, so that no first word is lost.
        previews = Task { [weak self, speech] in
            do {
                try await speech.loadRecognizer()
                await speech.forget()
                await speech.know((self?.words ?? []).map(\.word).filter { !$0.isEmpty })
                // The sentences before a pause are written once and do not change after.
                var done = "", written = 0
                var sentence: Int?
                // Of the sentence: the words of the last result, and how many of them show.
                var last: [String] = [], shown = 0
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(300))
                    while let (event, at) = try await self?.listen() {
                        if event == .started {
                            sentence = sentence ?? max(0, at - 3 * Self.chunk)
                        } else if let start = sentence, let samples = self?.samples {
                            let text = try await speech.transcribe(Array(samples[start..<at]))
                            done = Self.joined(done, DictationWord.correct(text, with: self?.words ?? []))
                            sentence = nil
                            (last, shown) = ([], 0)
                            self?.heard = done
                        }
                    }
                    // Silence is not written down: the model makes words of it.
                    guard let self, let start = sentence, samples.count - max(written, start) >= 3_200 else { continue }
                    written = samples.count
                    let text = try await speech.transcribe(Array(samples[start..<written]))
                    guard !Task.isCancelled else { return }
                    let corrected = DictationWord.correct(text, with: words)
                    // A word shows once two results agree on it, and stays: the last ones are still guesses.
                    let now = corrected.split(separator: " ").map(String.init)
                    let agreed = zip(last, now).prefix { DictationWord.letters($0) == DictationWord.letters($1) }.count
                    last = now
                    if agreed > shown {
                        shown = agreed
                        // No closing mark yet: it comes and goes while the sentence grows.
                        heard = Self.joined(done, now.prefix(agreed).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ".,!? ")))
                    }
                    // A sentence with no pause is closed, to keep the text as quick to write.
                    if written - start > Self.window {
                        done = Self.joined(done, corrected)
                        heard = done
                        sentence = written
                        (last, shown) = ([], 0)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(error.localizedDescription)
            }
        }
    }

    /// The next start or end of speech in what was not searched yet, and where its chunk ends.
    private func listen() async throws -> (SpeechEvent, Int)? {
        while samples.count - scanned >= Self.chunk {
            let start = scanned
            scanned += Self.chunk
            if let event = try await speech.hear(Array(samples[start..<scanned])), event == .started || event == .ended {
                // The chunks before hold the first sound.
                if event == .started, spoke == nil { spoke = max(0, start - 2 * Self.chunk) }
                return (event, start + Self.chunk)
            }
        }
        return nil
    }

    private static func joined(_ first: String, _ second: String) -> String {
        [first, second].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func finish() {
        guard phase == .listening else { return }
        phase = .writing
        play(stopSound)
        finishing = Task { [weak self, speech] in
            do {
                // The last word's sound is still on its way.
                try await Task.sleep(for: .milliseconds(120))
                guard let self else { return }
                stopRecording()
                previews?.cancel()
                // One transcription at a time.
                await previews?.value
                try await speech.loadRecognizer()
                while spoke == nil, try await listen() != nil {}
                var words = ""
                // Before the cleanup, which makes other words of names it does not know.
                if let spoke {
                    let text = try await speech.transcribe(Array(samples[spoke...]), listeningFor: spokenWords, names: names)
                    words = DictationWord.correct(text, with: self.words)
                }
                try Task.checkCancellation()
                guard !words.isEmpty else { return fail("No words were heard.") }
                // A few words, as of a search, need no model: they come with their punctuation.
                if cleans, words.split(separator: " ").count > 4 {
                    phase = .cleaning
                    words = await corrected(words)
                    try Task.checkCancellation()
                }
                keys.remove(Self.cancelKey)
                // Kept also where the paste fails.
                state.dictations.add(words)
                try await deliver(words)
            } catch is CancellationError {
                return
            } catch {
                self?.fail(error.localizedDescription)
            }
        }
    }

    /// `words` cleaned as the app in front wants them.
    private func corrected(_ words: String) async -> String {
        let style = AppStyle.current(styles, others: others)
        if !style.instructions.isEmpty { return await Cleanup.clean(words, wishes: style.instructions) }
        // Without the model downloaded, Apple's corrects.
        guard hasCleaner else { return await Cleanup.clean(words) }
        let cleaned = try? await cleaner.clean(words, style: style)
        return cleaned.map { Cleanup.accept($0, for: words) } ?? words
    }

    private func deliver(_ words: String) async throws {
        let reason = try await Paste.insert(words) {
            // Gone as soon as the words are in, not after the check that they are.
            self.phase = .idle
            self.panel.hide()
        } landed: { field in
            self.watch(field, for: words)
        }
        // Not where another dictation has started meanwhile.
        guard let reason, phase != .listening else { return }
        deadline = Date().addingTimeInterval(Self.copyTime)
        phase = .unpasted(words, reason: reason)
        panel.show()
        expire()
    }

    /// Closes the panel at `deadline`.
    private func expire() {
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.copyTime))
            if !Task.isCancelled { self?.cancel() }
        }
    }

    /// The dictionary's words that the user recorded.
    private var spokenWords: [SpokenWord] {
        words.compactMap { word in
            guard !word.word.isEmpty, let recordings = sounds[word.id] else { return nil }
            return SpokenWord(word: word.word, forms: [word.word] + word.heard.components(separatedBy: ",").filter { !$0.isEmpty },
                              recordings: recordings)
        }
    }

    /// The dictionary's words, in lower case with no marks.
    private var names: Set<String> { Set(words.map { DictationWord.letters($0.word) }) }

    /// Asks about the first word of `text` that the user corrects in `field`.
    private func watch(_ field: Paste.Field, for text: String) {
        watching?.cancel()
        watching = Task { [weak self] in
            guard let found = await WordCorrection.watch(field.text, pasted: text, read: { field.now }),
                  !Task.isCancelled, let self, phase == .idle, !ignored.contains(DictationWord.letters(found.word)),
                  adds(found) || sounds[entry(for: found)?.id ?? UUID()] == nil else { return }
            phase = .suggesting(found)
            deadline = Date().addingTimeInterval(Self.copyTime)
            panel.show()
            expire()
        }
    }

    private func entry(for found: WordCorrection) -> DictationWord? {
        words.first { DictationWord.letters($0.word) == DictationWord.letters(found.word) }
    }

    /// The text to write the word for from now on: none for a common word, which the user also says.
    private func form(of found: WordCorrection) -> String {
        DictationWord.isCommon(found.heard) ? "" : found.heard
    }

    /// Whether the dictionary lacks the word, or the way that it was written.
    func adds(_ found: WordCorrection) -> Bool {
        guard let entry = entry(for: found) else { return true }
        let form = DictationWord.letters(form(of: found))
        return !form.isEmpty && !entry.heard.components(separatedBy: ",").contains { DictationWord.letters($0) == form }
    }

    /// Puts the word into the dictionary, and closes the question or lets the user record the word.
    func learn(_ found: WordCorrection, recording: Bool) {
        if adds(found) {
            let form = form(of: found)
            if let index = words.firstIndex(where: { $0.id == entry(for: found)?.id }) {
                words[index].heard = [words[index].heard, form].filter { !$0.isEmpty }.joined(separator: ", ")
            } else {
                words.append(DictationWord(word: found.word, heard: form))
            }
        }
        guard recording, let word = entry(for: found) else { return cancel() }
        expiry?.cancel()
        phase = .recording
        record(word.word) { [weak self] takes in
            guard let self else { return }
            save(word.word, heard: Self.forms(word.heard, adding: takes.heard, for: word.word), recordings: takes.sounds, as: word.id)
            cancel()
        }
    }

    func ignore(_ found: WordCorrection) {
        ignored.append(DictationWord.letters(found.word))
        cancel()
    }

    /// Records `word`, or says in the recorder why it cannot. With `checks`, the user can then try it in a sentence.
    func record(_ word: String, checks: Bool = false, sound: (any SoundIO)? = nil, done: @escaping (WordRecorder.Takes) -> Void) {
        guard ![.listening, .writing, .cleaning].contains(phase) else { return recorder.fail("Finish the dictation first.") }
        guard state.voice == nil else { return recorder.fail("End the voice chat first.") }
        guard state.voiceModels.hears else { return recorder.fail("Download the speech model in Dictation Settings first.") }
        // Closes what the panel shows, except where it shows the recording.
        if phase != .recording { cancel() }
        let check = { [weak self] (samples: [Float], takes: WordRecorder.Takes) -> String in
            guard let self else { return "" }
            let new = DictationWord(word: word, heard: Self.forms("", adding: takes.heard, for: word))
            let spoken = spokenWords.filter { DictationWord.letters($0.word) != DictationWord.letters(word) }
                + [SpokenWord(word: word, forms: [word], recordings: takes.sounds)]
            let text = try await speech.transcribe(samples, listeningFor: spoken, names: names.union([DictationWord.letters(word)]))
            return DictationWord.correct(text, with: words + [new])
        }
        recorder.start(word, speech: speech, sound: sound ?? DeviceSound(), check: checks ? check : nil, done: done)
    }

    /// `heard` with the texts that speech recognition wrote for `word`, except common words, which the user also says.
    static func forms(_ heard: String, adding texts: [String], for word: String) -> String {
        var forms = heard.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for text in texts {
            let form = text.replacing(",", with: "").trimmingCharacters(in: .alphanumerics.inverted)
            let letters = DictationWord.letters(form)
            guard !letters.isEmpty, letters != DictationWord.letters(word), !forms.contains(where: { DictationWord.letters($0) == letters }),
                  !form.split(separator: " ").allSatisfy({ DictationWord.isCommon($0.trimmingCharacters(in: .alphanumerics.inverted)) })
            else { continue }
            forms.append(form)
        }
        return forms.joined(separator: ", ")
    }

    /// Puts `word` into the dictionary, in the place of the one with `id` or the same letters. Without `recordings`, it keeps its own.
    func save(_ word: String, heard: String, recordings: [SpeechSound]?, as id: UUID? = nil) {
        var entry = DictationWord(word: word, heard: heard)
        if let index = words.firstIndex(where: { $0.id == id }) ?? words.firstIndex(where: { DictationWord.letters($0.word) == DictationWord.letters(word) }) {
            entry.id = words[index].id
            words[index] = entry
        } else {
            words.append(entry)
        }
        if let recordings { sounds[entry.id] = recordings }
    }

    func delete(_ id: UUID) {
        words.removeAll { $0.id == id }
    }

    private static func cue(_ name: String) -> NSSound? {
        Bundle.resources.url(forResource: name, withExtension: "wav", subdirectory: "Sounds")
            .flatMap { NSSound(contentsOf: $0, byReference: true) }
    }

    private func play(_ sound: NSSound?) {
        sound?.stop()
        sound?.volume = 0.35
        sound?.play()
    }

    private func stopRecording() {
        recording?.cancel()
        sound?.stop()
        sound = nil
        level = 0
    }

    private func fail(_ message: String) {
        previews?.cancel()
        stopRecording()
        keys.remove(Self.cancelKey)
        phase = .failed(message)
    }
}
