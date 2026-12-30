import Accelerate
import CoreML
import FluidAudio
import Foundation

/// How speech sounds to Parakeet: its encoder's 1,024 numbers for each 80 ms, each frame scaled to length 1.
struct SpeechSound: Codable, Equatable, Sendable {
    static let width = 1024
    /// The samples of one frame, and the most the encoder takes at a time.
    static let step = 1280, window = 240_000

    private let data: Data

    init(_ values: [Float]) {
        data = values.withUnsafeBytes { Data($0) }
    }

    var values: [Float] {
        let size = data.count / MemoryLayout<Float>.stride
        return [Float](unsafeUninitializedCapacity: size) { buffer, count in
            _ = data.copyBytes(to: buffer)
            count = size
        }
    }

    var count: Int { data.count / MemoryLayout<Float>.stride / Self.width }

    subscript(frames: Range<Int>) -> SpeechSound {
        SpeechSound(Array(values[frames.lowerBound * Self.width..<frames.upperBound * Self.width]))
    }

    /// The frames of `samples` that hold the word: the room's noise, and a click before or after, are no part of it.
    static func spoken(in samples: [Float]) -> Range<Int>? {
        let loudness = stride(from: 0, to: samples.count, by: step).map { start in
            vDSP.rootMeanSquare(samples[start..<min(start + step, samples.count)])
        }
        guard let top = loudness.max(), top > 0 else { return nil }
        // The pauses around the word tell how loud the room is.
        let room = loudness.sorted()[loudness.count / 5]
        let least = room + (top - room) * 0.15
        var runs: [Range<Int>] = []
        for index in loudness.indices where loudness[index] > least {
            // A word may have a short silence in it, as before a "t".
            if let last = runs.last, index - last.upperBound <= 2 {
                runs[runs.count - 1] = last.lowerBound..<index + 1
            } else {
                runs.append(index..<index + 1)
            }
        }
        func weight(_ run: Range<Int>) -> Float { loudness[run].reduce(0) { $0 + $1 - room } }
        guard let word = runs.max(by: { weight($0) < weight($1) }) else { return nil }
        return word.count < 3 ? max(0, word.lowerBound - 1)..<min(loudness.count, word.upperBound + 1) : word
    }

    /// Where in `speech` one of `recordings` is said, and how far its sound is from it: 0 is the same.
    static func places(of recordings: [SpeechSound], in speech: SpeechSound) -> [(frames: Range<Int>, distance: Float)] {
        let columns = speech.count
        guard columns > 0 else { return [] }
        var turned = [Float](repeating: 0, count: columns * width)
        vDSP_mtrans(speech.values, 1, &turned, 1, vDSP_Length(width), vDSP_Length(columns))
        // For each frame of the speech, the closest that a recording which ends there comes, and where it starts.
        var closest = [(frames: Range<Int>, distance: Float)?](repeating: nil, count: columns)
        for recording in recordings where recording.count > 0 {
            let rows = recording.count
            var likeness = [Float](repeating: 0, count: rows * columns)
            vDSP_mmul(recording.values, 1, turned, 1, &likeness, 1,
                      vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(width))
            // The word may be said faster or slower than recorded: either side may stay on a frame.
            var paths = (0..<columns).map { (cost: 1 - likeness[$0], start: $0) }
            for row in 1..<max(1, rows) {
                var next = paths
                for column in 0..<columns {
                    var best = paths[column]
                    if column > 0 {
                        if paths[column - 1].cost < best.cost { best = paths[column - 1] }
                        if next[column - 1].cost < best.cost { best = next[column - 1] }
                    }
                    next[column] = (best.cost + 1 - likeness[row * columns + column], best.start)
                }
                paths = next
            }
            for (column, path) in paths.enumerated() {
                let length = column + 1 - path.start
                guard length * 2 >= rows, length <= rows * 2 else { continue }
                let distance = path.cost / Float(length + rows)
                if distance < closest[column]?.distance ?? .infinity { closest[column] = (path.start..<column + 1, distance) }
            }
        }
        var places: [(frames: Range<Int>, distance: Float)] = []
        for place in closest.compactMap({ $0 }).filter({ $0.distance < SpokenWord.near }).sorted(by: { $0.distance < $1.distance })
        where !places.contains(where: { $0.frames.overlaps(place.frames) }) {
            places.append(place)
        }
        return places
    }
}

extension AsrModels {
    /// How `samples`, no more than `SpeechSound.window`, sound.
    func sound(of samples: some Collection<Float>) throws -> SpeechSound {
        let audio = try MLMultiArray(shape: [1, NSNumber(value: SpeechSound.window)], dataType: .float32)
        audio.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            buffer.update(repeating: 0)
            _ = buffer.update(fromContentsOf: samples)
        }
        let length = try MLMultiArray(shape: [1], dataType: .int32)
        length[0] = NSNumber(value: samples.count)
        let given = try MLDictionaryFeatureProvider(dictionary: ["audio_signal": audio, "audio_length": length])
        let prepared = try preprocessor.prediction(from: given)
        guard let encoder else { return SpeechSound([]) }
        var inputs: [String: MLFeatureValue] = [:]
        for name in encoder.modelDescription.inputDescriptionsByName.keys {
            inputs[name] = prepared.featureValue(for: name) ?? given.featureValue(for: name)
        }
        let output = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
        guard let array = output.featureValue(for: "encoder")?.multiArrayValue, array.shape.count == 3,
              let encoded = output.featureValue(for: "encoder_length")?.multiArrayValue else { return SpeechSound([]) }
        let width = SpeechSound.width, shape = array.shape.map(\.intValue)
        // The numbers of a frame come one after the other, or those of all the frames do.
        let framesFirst = shape[2] == width
        let frames = min(encoded[0].intValue, framesFirst ? shape[1] : shape[2],
                         (samples.count + SpeechSound.step - 1) / SpeechSound.step)
        let numbers = MLShapedArray<Float>(converting: array).scalars
        var values = [Float](repeating: 0, count: frames * width)
        for frame in 0..<frames {
            for index in 0..<width {
                values[frame * width + index] = framesFirst ? numbers[frame * width + index] : numbers[index * shape[2] + frame]
            }
            let row = frame * width..<(frame + 1) * width
            let size = max(vDSP.sumOfSquares(values[row]).squareRoot(), 1e-8)
            values.replaceSubrange(row, with: vDSP.divide(values[row], size))
        }
        return SpeechSound(values)
    }
}

/// A word of the dictionary with the user's recordings of it.
struct SpokenWord: Sendable {
    /// Below `sure` the sound alone tells that the word was said; up to `near`, it must also look like the word.
    static let sure: Float = 0.16, near: Float = 0.175

    let word: String
    /// The word, and the other ways it is written.
    let forms: [String]
    let recordings: [SpeechSound]

    /// Where the word was heard, in seconds.
    struct Place {
        let word: SpokenWord
        let start, end: Double
        let distance: Float
    }

    /// `words` with those at `places` written as the dictionary has them; nil where none changes.
    /// `names` are the dictionary's words, which no other takes the place of.
    static func write(_ words: [WordTiming], places: [Place], names: Set<String>) -> String? {
        var written = words.map(\.word), taken = Set<Int>(), changed = false
        func plain(_ index: Int) -> String { DictationWord.letters(words[index].word) }
        for place in places.sorted(by: { $0.distance < $1.distance }) {
            let touched = words.indices.filter { words[$0].startTime <= place.end && words[$0].endTime >= place.start }
            guard let first = touched.first, let last = touched.last,
                  !touched.contains(where: { plain($0) == DictationWord.letters(place.word.word) }) else { continue }
            // Speech recognition may have written it as two or three words. The ones most like it are it.
            var best: (run: ClosedRange<Int>, closeness: Double)?
            for start in max(0, first - 1)...last {
                for end in start...min(words.count - 1, start + 2)
                where end >= first && !(start...end).contains(where: { taken.contains($0) || names.contains(plain($0)) }) {
                    let text = (start...end).map { words[$0].word }.joined(separator: " ")
                    let closeness = place.word.forms.map { DictationWord.closeness(text, $0) }.max() ?? 0
                    if closeness > best?.closeness ?? 0 { best = (start...end, closeness) }
                }
            }
            guard let best, best.closeness >= (place.distance < sure ? 0.3 : 0.5) else { continue }
            let before = words[best.run.lowerBound].word.prefix { !$0.isLetter && !$0.isNumber }
            let after = words[best.run.upperBound].word.firstMatch(of: /(['’]s)?[^\p{L}\p{N}]*$/)?.output.0 ?? ""
            for index in best.run {
                written[index] = ""
                taken.insert(index)
            }
            written[best.run.lowerBound] = before + place.word.word + after
            changed = true
        }
        return changed ? written.filter { !$0.isEmpty }.joined(separator: " ") : nil
    }
}

/// Records a word of the dictionary: the user says it alone, `needed` times.
@MainActor @Observable
final class WordRecorder {
    static let needed = 3

    /// What the user's recordings gave.
    struct Takes: Equatable {
        var sounds: [SpeechSound] = []
        /// What speech recognition wrote for each.
        var heard: [String] = []
    }

    enum Step { case off, starting, recording, checking }

    private(set) var step = Step.off
    /// The word that is recorded now.
    private(set) var word = ""
    private(set) var takes = Takes()
    private(set) var level: Float = 0
    /// What dictation writes for the sentence that the user said to check the word.
    private(set) var checked: String?
    private(set) var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var sound: (any SoundIO)?

    /// `done` gets the recordings. With `check`, which writes down speech, the microphone then stays on for sentences.
    func start(_ word: String, speech: LocalSpeech, sound: any SoundIO, check: (([Float], Takes) async throws -> String)? = nil,
               done: @escaping (Takes) -> Void) {
        stop()
        self.word = word
        takes = Takes()
        checked = nil
        problem = nil
        step = .starting
        self.sound = sound
        task = Task { [weak self] in
            do {
                try await speech.loadRecognizer()
                let microphone = try await sound.start()
                guard !Task.isCancelled else { return sound.stop() }
                await speech.forget()
                self?.step = .recording
                let chunk = 4096
                var samples: [Float] = [], scanned = 0, began: Int?
                for await part in microphone {
                    guard !Task.isCancelled, let self else { return }
                    level = VoiceSession.loudness(part)
                    samples += part
                    while samples.count - scanned >= chunk {
                        let event = try await speech.hear(Array(samples[scanned..<scanned + chunk]))
                        scanned += chunk
                        // The chunks before hold the first sound.
                        if event == .started { began = max(0, scanned - 3 * chunk) }
                        guard event == .ended, let start = began else { continue }
                        began = nil
                        let said = Array(samples[start..<scanned])
                        if step == .checking {
                            let text = try await check?(said, takes)
                            guard !Task.isCancelled else { return }
                            checked = text
                            continue
                        }
                        guard let recording = try await speech.sound(of: said) else {
                            guard !Task.isCancelled else { return }
                            problem = "That did not sound like one word. Say only “\(word)”, then pause for a second."
                            continue
                        }
                        let text = try await speech.transcribe(said)
                        guard !Task.isCancelled else { return }
                        problem = nil
                        takes.sounds.append(recording)
                        takes.heard.append(text)
                        guard takes.sounds.count == Self.needed else { continue }
                        done(takes)
                        guard check != nil else { return stop() }
                        step = .checking
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(error.localizedDescription)
            }
        }
    }

    func fail(_ message: String) {
        stop()
        problem = message
    }

    func stop() {
        task?.cancel()
        task = nil
        sound?.stop()
        sound = nil
        step = .off
        level = 0
    }
}
