import CryptoKit
import FluidAudio
import Foundation
import Observation

/// The voice chat's models and voices on this Mac, and their downloads from Hugging Face.
@MainActor @Observable
final class VoiceModels {
    struct Voice: Identifiable, Equatable {
        /// As Kokoro names it: `af_heart`.
        let id: String

        var name: String { id.dropFirst(3).capitalized }
    }

    /// Kokoro's English voices, by accent and kind.
    nonisolated static let groups: [(title: String, voices: [Voice])] = [
        ("American, female", "af_"), ("American, male", "am_"), ("British, female", "bf_"), ("British, male", "bm_"),
    ].map { title, prefix in
        (title, KokoroAneConstants.englishVoices.filter { $0.hasPrefix(prefix) }.map(Voice.init))
    }

    nonisolated let folder: URL
    /// Whether all the models voice chat needs are here.
    private(set) var ready = false
    /// Which of the models are here: speech to text, text to speech, and the dictation's cleanup.
    private(set) var hears = false
    private(set) var speaks = false
    /// Whether the expressive voice's model is here.
    private(set) var hasNano = false
    private(set) var cleans = false
    /// Whether the model that tells speakers apart is here.
    private(set) var separates = false
    /// How much of the cleanup model has come, from 0 to 1.
    private(set) var progress = 0.0
    private(set) var voices: Set<String> = []
    /// What downloads now: voices' ids, and `models`.
    private(set) var downloading: Set<String> = []
    private(set) var problem: String?
    static let models = "models", recognizer = "recognizer", speaker = "speaker", cleaner = "cleaner"
    static let diarizer = "diarizer"

    init(folder: URL) {
        self.folder = folder
        look()
    }

    /// Where Kokoro keeps its voices.
    private var kokoro: URL { folder.appending(path: "Models/kokoro-82m-coreml/ANE") }

    func look() {
        ready = LocalSpeech.missing(in: folder).isEmpty
        hears = LocalSpeech.canTranscribe(in: folder) && !LocalSpeech.missing(in: folder).contains("silero-vad-coreml")
        speaks = !LocalSpeech.missing(in: folder).contains { $0.hasPrefix("kokoro") }
        hasNano = LocalSpeech.hasNano
        cleans = FileManager.default.fileExists(atPath: S1Mini.file(in: folder).path)
        separates = Self.separates(in: folder)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: kokoro.path)) ?? []
        voices = Set(files.filter { $0.hasSuffix(".bin") }.map { String($0.dropLast(4)) })
    }

    func downloadRecognizer() {
        download(Self.recognizer) { [folder] in try await LocalSpeech(folder: folder).downloadRecognizer() }
    }

    nonisolated static func separates(in folder: URL) -> Bool {
        ModelNames.OfflineDiarizer.requiredModels.allSatisfy {
            FileManager.default.fileExists(atPath: folder.appending(path: "Models/speaker-diarization/\($0)").path)
        }
    }

    func downloadDiarizer() {
        download(Self.diarizer) { [folder] in
            _ = try await OfflineDiarizerModels.load(from: folder.appending(path: "Models"))
        }
    }

    func downloadSpeaker() {
        download(Self.speaker) { [folder] in try await LocalSpeech(folder: folder).downloadSpeaker() }
    }

    func downloadNano() {
        download(LocalSpeech.nano) { [folder] in try await LocalSpeech(folder: folder).loadNano() }
    }

    func downloadCleaner() {
        progress = 0
        download(Self.cleaner) { [weak self, folder] in
            try await Self.fetch(S1Mini.download, digest: S1Mini.digest, to: S1Mini.file(in: folder)) { done in
                Task { @MainActor in self?.progress = done }
            }
        }
    }

    /// Downloads `url` to `file`, which appears only whole and as `digest` says.
    private nonisolated static func fetch(_ url: URL, digest: String, to file: URL,
                                          _ report: @escaping @Sendable (Double) -> Void) async throws {
        var watch: NSKeyValueObservation?
        defer { watch?.invalidate() }
        let part = file.appendingPathExtension("part")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let task = URLSession.shared.downloadTask(with: url) { got, response, error in
                do {
                    guard let got, (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw error ?? VoiceFailure(errorDescription: "The server did not send the file.")
                    }
                    // Gone once this returns.
                    try? FileManager.default.removeItem(at: part)
                    try FileManager.default.moveItem(at: got, to: part)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            watch = task.progress.observe(\.fractionCompleted) { progress, _ in report(progress.fractionCompleted) }
            task.resume()
        }
        let data = try Data(contentsOf: part, options: .mappedIfSafe)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
            try? FileManager.default.removeItem(at: part)
            throw VoiceFailure(errorDescription: "The file that came is not the expected one.")
        }
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: part, to: file)
    }

    func download(voice: String) {
        download(voice) { [kokoro] in
            _ = try await KokoroAneResourceDownloader.ensureVoicePack(voice, repoDirectory: kokoro)
        }
    }

    private func download(_ name: String, _ work: @escaping @Sendable () async throws -> Void) {
        guard downloading.insert(name).inserted else { return }
        problem = nil
        Task {
            do {
                try await work()
            } catch {
                problem = "The download failed: \(error.localizedDescription)"
            }
            downloading.remove(name)
            look()
        }
    }
}
