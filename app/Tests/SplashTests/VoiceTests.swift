import AVFoundation
import FluidAudio
import Foundation
import SwiftUI
import Testing

@testable import Splash

/// Hears a chunk's first sample as its event: 1 starts a turn, 2 pauses it, 3 goes on and -1 ends it.
private actor FakeSpeech: Speech {
    var spoken: [String] = []

    func load() {}
    func hear(_ chunk: [Float]) -> SpeechEvent? { [1: .started, 2: .paused, 3: .resumed, -1: .ended][chunk[0]] }
    func forget() {}
    func transcribe(_ samples: [Float]) -> String { "When do the blossoms peak?" }
    func synthesize(_ text: String, voice: String, speed: Float) -> [Float] {
        spoken.append(text)
        return [0]
    }
}

@MainActor private final class FakeSound: SoundIO {
    var microphone: AsyncStream<[Float]>.Continuation?
    var played = 0
    let playing = false
    let level: Float = 0

    func start() -> AsyncStream<[Float]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [Float].self)
        microphone = continuation
        return stream
    }

    func play(_ samples: [Float]) { played += 1 }
    func silence() {}
    func stop() { microphone?.finish() }
}

struct VoiceTextTests {
    @Test func aReplyIsSpokenBySentenceAsItArrives() {
        let parts = ["Sure", ". It costs 3.", "5 dollars! Here:\n1. **Open** [the page](https://a.b/c)\n```sh\nls. -l\n", "```\nDone"]
        var text = "", offset = 0, found: [[String]] = []
        for part in parts {
            text += part
            found.append(VoiceText.sentences(of: text, from: &offset, done: false))
        }
        found.append(VoiceText.sentences(of: text, from: &offset, done: true))
        #expect(found == [[], ["Sure."], ["It costs 3.5 dollars!", "Here:", "Open the page"], [VoiceText.code], ["Done"]])
    }
}

struct VoiceTagTests {
    @Test func soundTagsAreNotSpokenByAVoiceWithoutThem() {
        #expect(VoiceText.untagged("[sigh] It is gone. [laugh]") == "It is gone.")
    }
}

@MainActor
@Suite(.serialized)
struct VoiceSessionTests {
    @Test func aSpokenTurnIsSentAndItsReplySpoken() async throws {
        let runtime = try FakeRuntime("voice", launcher: "chat_server")
        defer { try? FileManager.default.removeItem(at: runtime.root) }
        let state = runtime.state()
        state.server.start("test-model", settings: ServeSettings(values: ["--port": String(runtime.port)]))
        try await waitFor(state.server.phase == .ready && state.server.reasoning != nil)
        let target = try #require(state.voiceTarget(for: nil))
        #expect(target.instructions.hasSuffix(VoiceText.instructions) && target.effort == "none")

        let speech = FakeSpeech(), sound = FakeSound()
        let voice = VoiceSession(state: state, speech: speech, sound: sound)
        voice.start()
        try await waitFor(voice.phase == .listening)
        let reply = "Spring in Kyoto is short: the blossoms peak in early April."
        // The greeting is the model's own, and the chat doesn't keep it.
        #expect(sound.played == 1 && voice.said == reply && state.chats.current == nil)
        // The model has read the voice chat's prompt by then.
        let warmed = try String(contentsOf: runtime.root.appending(path: "warmed"), encoding: .utf8)
        #expect(warmed.contains("create_agent"))
        sound.played = 0
        for first: Float in [0, 1, 0, -1] {
            sound.microphone?.yield([Float](repeating: first, count: 4096))
        }
        try await waitFor(sound.played > 0, "the answer aloud")
        try await waitFor(voice.phase == .listening && state.chats.streaming == nil, "the next turn")
        #expect(voice.heard == "When do the blossoms peak?")
        #expect(voice.said == reply)
        #expect(await speech.spoken == [reply, reply])
        #expect(state.chats.current?.messages.map(\.text) == ["When do the blossoms peak?", reply])
        await Snapshot.save("voice", size: CGSize(width: 720, height: 640), VoiceView(voice: voice).environment(state))
        // The answer asked for at the last pause is the one that is used, and one asked for too early is dropped.
        let asked = runtime.root.appending(path: "asked")
        try? FileManager.default.removeItem(at: asked)
        for first: Float in [1, 2] {
            sound.microphone?.yield([Float](repeating: first, count: 4096))
        }
        try await waitFor((try? String(contentsOf: asked, encoding: .utf8)) == "x", "the answer asked for early")
        #expect(state.chats.current?.messages.count == 2 && voice.phase == .listening)
        for first: Float in [3, 2, -1] {
            sound.microphone?.yield([Float](repeating: first, count: 4096))
        }
        try await waitFor(state.chats.current?.messages.count == 4 && voice.phase == .listening, "the second turn")
        #expect(state.chats.current?.messages.last?.text == reply && voice.note == nil)
        #expect(try String(contentsOf: asked, encoding: .utf8).count == 2)
        // Muted, the same sounds start no turn.
        voice.toggleMute()
        for first: Float in [1, -1] {
            sound.microphone?.yield([Float](repeating: first, count: 4096))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(voice.phase == .listening && state.chats.current?.messages.count == 4)
        voice.toggleMute()

        // Another chat open, the turn still goes to the voice chat's own.
        let own = try #require(voice.conversation)
        state.newChat()
        voice.answer("And in May?")
        try await waitFor(voice.phase == .listening && state.chats.streaming == nil && voice.said == reply, "the second answer")
        #expect(state.chats.selection == nil && state.chats.conversations.count == 1)
        #expect(state.chats.conversations.first { $0.id == own }?.messages.count == 6)
        state.voice = voice
        state.section = .voice
        await Snapshot.save("settings-voice", size: CGSize(width: 1120, height: 780), ChatScreen().environment(state))
        state.section = .terminal
        await Snapshot.save("settings-terminal", size: CGSize(width: 1120, height: 780), ChatScreen().environment(state))
        state.section = .mcp
        await Snapshot.save("voice-bar", size: CGSize(width: 1120, height: 600), ChatScreen().environment(state))
        voice.end()
        state.quit()
        try await waitFor(!state.server.running)
    }
}

@MainActor
struct VoiceModelsTests {
    @Test func theVoicesOnThisMacAreThoseWithAFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "splash-voices-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let kokoro = folder.appending(path: "Models/kokoro-82m-coreml/ANE")
        try FileManager.default.createDirectory(at: kokoro, withIntermediateDirectories: true)
        try Data().write(to: kokoro.appending(path: "bf_emma.bin"))
        let models = VoiceModels(folder: folder)
        #expect(models.voices == ["bf_emma"] && !models.ready)
        #expect(VoiceModels.groups.flatMap(\.voices).count == 28)
    }
}

struct MeetingEchoTests {
    @Test func theMicrophoneFollowsWhatTheComputerPlayed() {
        // Loudness that changes every 20 ms, and the same 200 ms later and quieter.
        func track(_ seed: UInt64) -> [Float] {
            var state = seed
            return (0..<200).flatMap { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return [Float](repeating: Float(state >> 40) / Float(1 << 24) * 0.5, count: 320)
            }
        }
        let played = track(1), echo = [Float](repeating: 0, count: 3200) + played.map { $0 * 0.2 }
        func read(_ samples: [Float]) -> (Range<Int>) -> [Float] { { Array(samples[$0.clamped(to: 0..<samples.count)]) } }
        #expect(MeetingWork.follows(read(echo), read(played), from: 0, to: 3))
        #expect(!MeetingWork.follows(read(track(2)), read(played), from: 0, to: 3))
        // Too short to tell.
        #expect(!MeetingWork.follows(read(echo), read(played), from: 1, to: 1.5))
    }
}

/// With the real models, where `SPLASH_VOICE_MODELS` names the folder that holds `Models`.
struct LocalSpeechTests {
    static let folder = ProcessInfo.processInfo.environment["SPLASH_VOICE_MODELS"]

    @Test(.enabled(if: folder != nil)) func whatKokoroSaysIsFoundAndWrittenDown() async throws {
        let speech = LocalSpeech(folder: URL(filePath: Self.folder!))
        try await speech.load()
        let start = ContinuousClock.now
        let voiced = try await speech.synthesize("The weather is nice today.", voice: "af_heart", speed: 1)
        for voice in ["bf_emma", "am_michael"] {
            #expect(try await !speech.synthesize("Hello.", voice: voice, speed: 1.4).isEmpty)
        }
        print("synthesized in \(ContinuousClock.now - start)")
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(voiced.count)))
        buffer.frameLength = buffer.frameCapacity
        voiced.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: voiced.count) }
        let samples = try AudioConverter().resampleBuffer(buffer) + [Float](repeating: 0, count: 32_000)
        var events: [SpeechEvent] = []
        for at in stride(from: 0, to: samples.count - 4095, by: 4096) {
            if let event = try await speech.hear(Array(samples[at..<at + 4096])) { events.append(event) }
        }
        #expect(events.first == .started && events.suffix(2) == [.paused, .ended])
        let words = try await speech.transcribe(samples)
        #expect(words.lowercased().contains("weather is nice"), "\(words)")
    }

    @Test(.enabled(if: folder != nil)) func unusedModelsGoAndComeBack() async throws {
        let folder = URL(filePath: Self.folder!)
        let speech = LocalSpeech(folder: folder, idle: .milliseconds(300))
        try await speech.load()
        let voiced = try await speech.synthesize("Hello.", voice: "af_heart", speed: 1)
        #expect(await speech.holdsModels && !voiced.isEmpty)
        try await Task.sleep(for: .milliseconds(900))
        #expect(await !speech.holdsModels)
        #expect(try await speech.synthesize("Hello.", voice: "af_heart", speed: 1).isEmpty == false)
        _ = try await speech.hear([Float](repeating: 0, count: 4096))
        _ = try await speech.transcribe([])
        #expect(await speech.holdsModels)

        let cleaner = S1Mini(file: S1Mini.file(in: folder), idle: .milliseconds(300))
        for _ in 0..<2 {
            #expect(try await cleaner.clean("so um we meet on tuesday", style: .others).lowercased().contains("tuesday"))
            #expect(await cleaner.holdsModel)
            try await Task.sleep(for: .milliseconds(900))
            #expect(await !cleaner.holdsModel)
        }
    }
}
