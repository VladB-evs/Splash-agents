import Accelerate
import AppKit
import CryptoKit
import llama

/// Searches the past chats by meaning and by words. Each question with its answer is embedded once by
/// "Qwen3-Embedding", run inside the app by llama.cpp, and only what is new is embedded again. The model
/// leaves the memory once it was not used for `idle`. Without the model, the search goes by words alone.
actor ChatSearch {
    static let size = 639_150_592
    static let digest = "06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439"
    static let download = URL(string:
        "https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/main/Qwen3-Embedding-0.6B-Q8_0.gguf")!

    /// Where the model is kept in the voice models' `folder`.
    nonisolated static func file(in folder: URL) -> URL {
        folder.appending(path: "Models/qwen3-embedding/Qwen3-Embedding-0.6B-Q8_0.gguf")
    }

    /// A part of one chat: a question with the answer, or a piece of a long one.
    struct Passage: Equatable, Sendable {
        let chat: UUID
        let title: String
        let date: Date
        let text: String

        /// What names its vector: the same text is never embedded twice.
        var key: String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    }

    /// Characters of a passage.
    static let length = 1500
    /// Passages in a result.
    static let found = 5
    /// The query's form, which the model's makers ask for.
    private static let instruction = "Instruct: Given a question, retrieve passages of past chats that answer it\nQuery:"

    private let model: URL
    private let index: URL
    private let idle: Duration
    /// The vectors by passage key; nil until read.
    private var vectors: [String: [Float16]]?
    private var loaded: OpaquePointer?
    private var context: OpaquePointer?
    private var release: Task<Void, Never>?
    private var waiting: Task<Void, Never>?
    private var watchesExit = false

    init(model: URL, index: URL, idle: Duration = .seconds(60)) {
        self.model = model
        self.index = index
        self.idle = idle
    }

    private var hasModel: Bool { FileManager.default.fileExists(atPath: model.path) }

    // MARK: Passages

    /// Questions with their answers, without tool results: a web page's text must not come back as memory.
    nonisolated static func passages(of chats: [Conversation]) -> [Passage] {
        chats.flatMap { chat -> [Passage] in
            var passages: [Passage] = []
            var question = ""
            for message in chat.messages {
                if message.role == .user {
                    question = message.text
                    continue
                }
                guard !message.text.isEmpty, !question.isEmpty else { continue }
                // The question stays with each piece of a long answer.
                let head = "Question: \(question.prefix(length / 3))\nAnswer: "
                var rest = Substring(message.text)
                while !rest.isEmpty {
                    var piece = rest.prefix(length - head.count)
                    if piece.endIndex < rest.endIndex, let end = piece.lastIndex(where: \.isWhitespace),
                       piece.distance(from: piece.startIndex, to: end) > piece.count / 2 {
                        piece = piece[...end]
                    }
                    rest = rest[piece.endIndex...]
                    passages.append(Passage(chat: chat.id, title: chat.title, date: chat.updated, text: head + piece))
                }
                question = ""
            }
            return passages
        }
    }

    // MARK: Index

    /// Indexes once the chats were quiet for `delay`, so that it does not compete with a reply.
    func schedule(_ chats: [Conversation], after delay: Duration = .seconds(30)) {
        waiting?.cancel()
        waiting = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            try? await update(Self.passages(of: chats))
        }
    }

    /// Embeds the passages that are new and drops the vectors of those that are gone. Returns how many it embedded.
    @discardableResult
    func update(_ passages: [Passage]) async throws -> Int {
        guard hasModel else { return 0 }
        var kept = read()
        let keys = passages.map(\.key)
        let current = Set(keys)
        let before = kept.count
        kept = kept.filter { current.contains($0.key) }
        var added = 0
        // What is done stays, also when a newer update or a failure ends this one.
        defer {
            if added > 0 || kept.count != before { write(kept) }
        }
        vectors = kept
        for (key, passage) in zip(keys, passages) where vectors?[key] == nil {
            // Lets a search, or the chats' next change, in between two passages.
            await Task.yield()
            try Task.checkCancellation()
            let vector = try embed(passage.text)
            kept[key] = vector
            vectors?[key] = vector
            added += 1
        }
        return added
    }

    private func read() -> [String: [Float16]] {
        if let vectors { return vectors }
        let stored = (try? Data(contentsOf: index))
            .flatMap { try? PropertyListDecoder().decode([String: Data].self, from: $0) } ?? [:]
        let read = stored.mapValues { data in data.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) } }
        vectors = read
        return read
    }

    private func write(_ kept: [String: [Float16]]) {
        vectors = kept
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(kept.mapValues { $0.withUnsafeBytes { Data($0) } }) else { return }
        try? FileManager.default.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: index, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: index.path)
    }

    // MARK: Search

    /// What `search_chats` answers.
    func search(_ query: String, in chats: [Conversation]) async -> String {
        let passages = Self.passages(of: chats)
        guard !passages.isEmpty else { return "No past chat is saved." }
        var note = ""
        var asked: [Float16]?
        if hasModel {
            waiting?.cancel()
            do {
                try await update(passages)
                asked = try embed(Self.instruction + query)
            } catch {
                note = "(Only words were searched: \(error.localizedDescription))\n\n"
            }
        }
        let best = Self.best(passages, for: query, vector: asked, in: vectors ?? [:])
        guard !best.isEmpty else { return note + "Nothing about this was found in past chats." }
        let results: [String] = best.map { passage in
            let day: String = passage.date.formatted(.iso8601.year().month().day())
            return "Chat “\(passage.title)”, \(day):\n\(passage.text)"
        }
        return note + results.joined(separator: "\n\n---\n\n")
    }

    /// The closest passages: the meaning's likeness, and the share of the query's words that are there.
    nonisolated static func best(_ passages: [Passage], for query: String, vector: [Float16]?,
                                 in vectors: [String: [Float16]]) -> [Passage] {
        let words = Set(query.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 2 }.map(String.init))
        var scored: [(passage: Passage, score: Float)] = []
        for passage in passages {
            let there: Int = words.count { passage.text.localizedStandardContains($0) }
            let present: Float = words.isEmpty ? 0 : Float(there) / Float(words.count)
            if let vector, let other = vectors[passage.key], other.count == vector.count {
                // Both have length 1.
                var likeness: Float = 0
                for index in vector.indices { likeness += Float(vector[index]) * Float(other[index]) }
                let score: Float = likeness + 0.15 * present
                scored.append((passage, score))
            } else if vector != nil || present > 0 {
                scored.append((passage, present))
            }
        }
        scored.sort { one, other in
            one.score != other.score ? one.score > other.score : one.passage.date > other.passage.date
        }
        return scored.prefix(found).map(\.passage)
    }

    // MARK: Model

    private func load() throws {
        guard context == nil else { return }
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
        var modelParameters = llama_model_default_params()
        modelParameters.n_gpu_layers = 99
        guard let loaded = llama_model_load_from_file(model.path, modelParameters) else {
            throw VoiceFailure(errorDescription: "The search model does not load. Delete it and download it again.")
        }
        var parameters = llama_context_default_params()
        parameters.n_ctx = 2048
        parameters.n_batch = 2048
        parameters.n_ubatch = 2048
        parameters.embeddings = true
        parameters.pooling_type = LLAMA_POOLING_TYPE_LAST
        guard let context = llama_init_from_model(loaded, parameters) else {
            llama_model_free(loaded)
            throw VoiceFailure(errorDescription: "The search model does not start.")
        }
        self.loaded = loaded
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

    func unload() {
        if let context { llama_free(context) }
        if let loaded { llama_model_free(loaded) }
        context = nil
        loaded = nil
    }

    /// The vector of `text`, of length 1.
    func embed(_ text: String) throws -> [Float16] {
        try load()
        release?.cancel()
        release = Task { [idle] in
            try? await Task.sleep(for: idle)
            if !Task.isCancelled { unload() }
        }
        guard let loaded, let context else { return [] }
        let vocabulary = llama_model_get_vocab(loaded)
        var tokens = [llama_token](repeating: 0, count: text.utf8.count + 16)
        let count = llama_tokenize(vocabulary, text, Int32(text.utf8.count), &tokens, Int32(tokens.count), true, true)
        tokens = Array(tokens.prefix(Int(max(0, count))).prefix(2047))
        // The vector is read at the end mark.
        let end = llama_vocab_eos(vocabulary)
        if tokens.last != end { tokens.append(end) }

        if let memory = llama_get_memory(context) { llama_memory_clear(memory, true) }
        var batch = llama_batch_init(Int32(tokens.count), 0, 1)
        defer { llama_batch_free(batch) }
        batch.n_tokens = Int32(tokens.count)
        for (index, token) in tokens.enumerated() {
            batch.token[index] = token
            batch.pos[index] = Int32(index)
            batch.n_seq_id[index] = 1
            batch.seq_id[index]![0] = 0
            batch.logits[index] = 1
        }
        guard llama_decode(context, batch) == 0, let values = llama_get_embeddings_seq(context, 0) else {
            throw VoiceFailure(errorDescription: "The search model failed.")
        }
        var vector = Array(UnsafeBufferPointer(start: values, count: Int(llama_model_n_embd(loaded))))
        var length: Float = 0
        vDSP_svesq(vector, 1, &length, vDSP_Length(vector.count))
        length = max(length.squareRoot(), .leastNormalMagnitude)
        vector = vector.map { $0 / length }
        return vector.map(Float16.init)
    }
}
