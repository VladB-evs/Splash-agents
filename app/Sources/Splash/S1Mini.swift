import Accelerate
import AppKit
import llama

/// "S1-mini" by "Superwhisper", a model that cleans dictated English, run inside the app by llama.cpp.
/// Its licence asks that the name stays as written. It leaves the memory once it was not used for `idle`.
actor S1Mini {
    static let size = 484_219_808
    static let digest = "3b41ebe2502cbd03e811d5d16b022f5ab551eda58d62597d152f89535003c634"
    static let download = URL(string: "https://huggingface.co/superwhisper/s1-mini-GGUF/resolve/main/s1-mini-q4_k_m.gguf")!

    /// Where the model is kept in the voice models' `folder`.
    nonisolated static func file(in folder: URL) -> URL {
        folder.appending(path: "Models/s1-mini/s1-mini-q4_k_m.gguf")
    }

    // The system prompt and the control line are the model's input format: it garbles any other.
    private static let system = """
        You are a text normalizer for speech-to-text transcripts. The input begins with a control line \
        specifying the styling, structure, and context settings; clean the transcript to match those \
        settings and output only the cleaned text.
        """
    /// The model is made for about 1,000 tokens at a time.
    private static let most = 500

    private let file: URL
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    /// The text that the context holds from its start.
    private var known: [llama_token] = []
    private let idle: Duration
    private var release: Task<Void, Never>?
    private var watchesExit = false

    init(file: URL, idle: Duration = .seconds(120)) {
        self.file = file
        self.idle = idle
    }

    var holdsModel: Bool { context != nil }

    private func releaseLater() {
        release?.cancel()
        release = Task { [idle] in
            try? await Task.sleep(for: idle)
            if !Task.isCancelled { unload() }
        }
    }

    func load() throws {
        defer { releaseLater() }
        guard context == nil else { return }
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
        var modelParameters = llama_model_default_params()
        modelParameters.n_gpu_layers = 99
        guard let model = llama_model_load_from_file(file.path, modelParameters) else {
            throw VoiceFailure(errorDescription: "The cleanup model does not load. Delete it and download it again.")
        }
        var parameters = llama_context_default_params()
        parameters.n_ctx = 4096
        parameters.n_batch = 4096
        guard let context = llama_init_from_model(model, parameters) else {
            llama_model_free(model)
            throw VoiceFailure(errorDescription: "The cleanup model does not start.")
        }
        self.model = model
        self.context = context
        guard !watchesExit else { return }
        watchesExit = true
        // llama.cpp aborts at exit while a model is still loaded, so the app's end waits for this.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: nil) { [self] _ in
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                await self.unload()
                done.signal()
            }
            _ = done.wait(timeout: .now() + 5)
        }
    }

    private func unload() {
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }
        context = nil
        model = nil
        known = []
    }

    /// `text` written as `style` says.
    func clean(_ text: String, style: AppStyle) throws -> String {
        try load()
        defer { releaseLater() }
        let words = text.split(separator: " ")
        // A long text goes in parts, without the greeting and sign-off each part would get.
        let long = words.count > Self.most
        let control = "[Styling: \(style.styling)] [Structure: \(style.lists ? "lists" : "prose")] "
            + "[Context: \(style.email && !long ? "email" : "general")]"
        return try stride(from: 0, to: words.count, by: Self.most).map { start in
            try answer(control + "\n" + words[start..<min(start + Self.most, words.count)].joined(separator: " "))
        }.joined(separator: " ")
    }

    private func answer(_ user: String) throws -> String {
        guard let model, let context else { return "" }
        // Qwen's chat template, with thinking off as the model needs it.
        let prompt = "<|im_start|>system\n\(Self.system)<|im_end|>\n<|im_start|>user\n\(user)<|im_end|>\n"
            + "<|im_start|>assistant\n<think>\n\n</think>\n\n"
        let vocabulary = llama_model_get_vocab(model)
        func tokenized(_ text: String) -> [llama_token] {
            var tokens = [llama_token](repeating: 0, count: text.utf8.count + 16)
            let count = llama_tokenize(vocabulary, text, Int32(text.utf8.count), &tokens, Int32(tokens.count), false, true)
            return Array(tokens.prefix(Int(max(0, count))))
        }
        let source = tokenized(user), tokens = tokenized(prompt)
        guard !tokens.isEmpty, tokens.count < 3072 else { throw VoiceFailure(errorDescription: "The text is too long to clean.") }

        let memory = llama_get_memory(context), choices = vDSP_Length(llama_vocab_n_tokens(vocabulary))
        var batch = llama_batch_init(Int32(tokens.count) + 16, 0, 1)
        defer { llama_batch_free(batch) }
        /// Reads `new` at `position`; `all`: an answer for each of them, else for the last.
        func read(_ new: some Collection<llama_token>, at position: Int, all: Bool) throws {
            batch.n_tokens = Int32(new.count)
            for (index, token) in new.enumerated() {
                batch.token[index] = token
                batch.pos[index] = Int32(position + index)
                batch.n_seq_id[index] = 1
                batch.seq_id[index]![0] = 0
                batch.logits[index] = all || index == new.count - 1 ? 1 : 0
            }
            guard llama_decode(context, batch) == 0 else { throw VoiceFailure(errorDescription: "The cleanup model failed.") }
        }
        func best(_ index: Int32) -> llama_token {
            var value: Float = 0, place: vDSP_Length = 0
            vDSP_maxvi(llama_get_logits_ith(context, index), 1, &value, &place, choices)
            return llama_token(place)
        }

        // The start is the same for each text, and stays read.
        var position = min(zip(known, tokens).prefix { $0 == $1 }.count, tokens.count - 1)
        if !llama_memory_seq_rm(memory, 0, Int32(position), -1) {
            llama_memory_clear(memory, true)
            position = 0
        }
        known = []
        try read(tokens[position...], at: position, all: false)
        known = tokens
        position = tokens.count

        // Most of the clean text is the text itself: the words that follow there are tried together, and those stay
        // that the model would have written.
        var written = [best(-1)]
        let most = min(tokens.count * 2 + 64, 4096 - tokens.count - 16)
        while !llama_vocab_is_eog(vocabulary, written.last!), written.count < most {
            try Task.checkCancellation()
            var guess: ArraySlice<llama_token> = []
            for size in [3, 2, 1] where written.count >= size && guess.isEmpty {
                let tail = written.suffix(size)
                let places = source.indices.filter { $0 + size <= source.count && source[$0..<$0 + size].elementsEqual(tail) }
                if let place = places.min(by: { abs($0 - written.count) < abs($1 - written.count) }) {
                    guess = source[(place + size)...].prefix(12)
                }
            }
            try read([written.last!] + guess, at: position, all: true)
            position += 1
            for (index, next) in (Array(guess) + [-1]).enumerated() {
                let token = best(Int32(index))
                written.append(token)
                guard token == next, !llama_vocab_is_eog(vocabulary, token) else { break }
                position += 1
            }
            // What was tried in vain.
            guard llama_memory_seq_rm(memory, 0, Int32(position), -1) else {
                known = []
                throw VoiceFailure(errorDescription: "The cleanup model failed.")
            }
        }

        var output: [UInt8] = []
        var piece = [CChar](repeating: 0, count: 256)
        for token in written where !llama_vocab_is_eog(vocabulary, token) {
            let length = llama_token_to_piece(vocabulary, token, &piece, Int32(piece.count), 0, false)
            if length > 0 { output += piece.prefix(Int(length)).map { UInt8(bitPattern: $0) } }
        }
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
