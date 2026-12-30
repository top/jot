import Foundation

public final class OpenAITranscriptionService: TranscriptionServicing, @unchecked Sendable {
    private let settings: SettingsStore
    private let apiKeyResolver: @Sendable (String) -> String?
    private let injectedSession: URLSession?
    private let lock = NSLock()
    private var sessionsByProvider: [String: URLSession] = [:]
    private var lastPolishContact = Date.distantPast

    public init(
        settings: SettingsStore = SettingsStore(),
        session: URLSession? = nil,
        apiKey: (@Sendable () -> String?)? = nil,
        apiKeyForProvider: (@Sendable (String) -> String?)? = nil
    ) {
        self.settings = settings
        self.injectedSession = session
        if let apiKeyForProvider {
            self.apiKeyResolver = apiKeyForProvider
        } else if let apiKey {
            self.apiKeyResolver = { _ in apiKey() }
        } else {
            self.apiKeyResolver = { providerId in KeychainStore.loadAPIKey(forProviderId: providerId) }
        }
    }

    deinit {
        let owned: [URLSession]
        lock.lock()
        owned = Array(sessionsByProvider.values)
        sessionsByProvider.removeAll()
        lock.unlock()
        for session in owned {
            session.invalidateAndCancel()
        }
    }

    /// Rotates pooled URLSessions so stale sockets, proxy/VPN state, or old
    /// provider endpoints are never reused. In-flight tasks finish normally.
    public func resetConnections(forProviderId providerId: String? = nil) {
        guard injectedSession == nil else { return }
        let displaced: [URLSession]
        lock.lock()
        if let providerId {
            displaced = sessionsByProvider.removeValue(forKey: providerId).map { [$0] } ?? []
        } else {
            displaced = Array(sessionsByProvider.values)
            sessionsByProvider.removeAll()
        }
        lock.unlock()
        for session in displaced {
            session.finishTasksAndInvalidate()
        }
    }

    private func session(forProviderId providerId: String) -> URLSession {
        if let injectedSession {
            return injectedSession
        }
        lock.lock()
        defer { lock.unlock() }
        if let existing = sessionsByProvider[providerId] {
            return existing
        }
        let created = URLSession(configuration: OpenAIClient.makeEphemeralConfiguration(timeoutForResource: 300))
        sessionsByProvider[providerId] = created
        return created
    }

    /// Everything one dictation needs, read once. A Settings edit mid-request (or
    /// mid live session) must not mix providers, models, or misreport modelID.
    public struct Pipeline: Sendable {
        public struct Endpoint: Sendable {
            let providerId: String
            let config: OpenAIConfig
            let key: String
        }
        let oneStep: Bool
        let cleanupEnabled: Bool
        let asr: Endpoint
        let llm: Endpoint
        let activePromptText: String
        let vocabulary: [String]
        let spellings: [(wrong: String, right: String)]
        let rules: [ReplacementEngine.Rule]

        var asrReady: Bool { asr.config.isConfigured }
        var llmReady: Bool { llm.config.endpoint != nil }
        /// The path this pipeline will actually take is usable.
        public var isReady: Bool { oneStep ? llmReady : asrReady }
        var twoStepModelID: String { asr.config.asrModel }
        var polishedModelID: String { "\(asr.config.asrModel)+\(llm.config.llmModel)" }
        var oneStepModelID: String { llm.config.llmModel }
    }

    public func pipeline() -> Pipeline {
        let providers = settings.providers
        let config = settings.apiConfig
        let asrProvider = providers.first { $0.id == settings.asrProviderId } ?? providers.first
        let llmProvider = providers.first { $0.id == settings.llmProviderId } ?? providers.first
        let asrId = asrProvider?.id ?? "default"
        let llmId = llmProvider?.id ?? "default"
        let dictionary = DictionaryStore()
        return Pipeline(
            oneStep: settings.oneStepAudioChat && !config.llmModel.isEmpty,
            cleanupEnabled: settings.smartCleanupPassEnabled && !config.llmModel.isEmpty,
            asr: .init(providerId: asrId,
                       config: OpenAIConfig(baseURL: asrProvider?.baseURL ?? config.baseURL, asrModel: config.asrModel),
                       key: apiKeyResolver(asrId) ?? ""),
            llm: .init(providerId: llmId,
                       config: OpenAIConfig(baseURL: llmProvider?.baseURL ?? config.baseURL, asrModel: config.asrModel,
                                            llmModel: config.llmModel,
                                            llmThinkingEnabled: config.llmThinkingEnabled,
                                            llmThinkingControl: config.llmThinkingControl),
                       key: apiKeyResolver(llmId) ?? ""),
            activePromptText: settings.activePromptText,
            vocabulary: dictionary.sanitizedVocabulary(),
            spellings: dictionary.spellings(),
            rules: dictionary.replacementRules()
        )
    }

    /// A stretch of the recording, recognised and (when asked) polished.
    struct Piece: Sendable {
        var raw: String
        var cleaned: String
        var modelID: String
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let startTime = Date()
        let p = pipeline()
        guard p.isReady else { throw TranscriptionError.auth }
        Log.transcription.info("Pipeline start: oneStep=\(p.oneStep), asrProvider=\(p.asr.providerId, privacy: .public), asrModel=\(p.asr.config.asrModel, privacy: .public), cleanupEnabled=\(p.cleanupEnabled)")
        let tone = PromptV1.toneCategory(forBundleID: context.targetAppBundleID)
        var pieces: [Piece] = []
        // Same pieces a live dictation is cut into: models and servers cap how
        // much audio one request may carry, recordings do not.
        if durationSeconds > SpeechSegmenter.Config.finalPieces.maxSeconds {
            var segmenter = SpeechSegmenter(config: .finalPieces)
            func send(_ pcm: Data) async throws {
                do { pieces.append(try await piece(pcm: pcm, pipeline: p, tone: tone)) } catch TranscriptionError.emptyTranscript {}
            }
            try await WAVEncoder.forEachPCMChunk(cafURL: audioURL) { chunk in
                for pcm in segmenter.append(chunk) { try await send(pcm) }
            }
            if segmenter.bufferMayHaveSpeech { try await send(segmenter.buffer) }
        } else {
            let wavURL = audioURL.deletingLastPathComponent().appendingPathComponent("audio.wav")
            defer { try? FileManager.default.removeItem(at: wavURL) }
            let encoded = try WAVEncoder.encode(cafURL: audioURL, wavURL: wavURL)
            pieces = [try await piece(wav: Data(contentsOf: encoded.url), seconds: durationSeconds, pipeline: p, tone: tone)]
        }
        let result = try result(pieces, pipeline: p)
        Log.transcription.notice("Pipeline completed in \(Self.elapsed(since: startTime), privacy: .public)")
        return result
    }

    /// Loads the polish model while the user is still talking. Skipped when it
    /// answered recently: a loaded model gains nothing.
    public func warmUp(context: DictationContext) {
        let p = pipeline()
        guard p.cleanupEnabled, !p.oneStep, p.llmReady else { return }
        let due = lock.withLock {
            guard Date().timeIntervalSince(lastPolishContact) > 300 else { return false }
            lastPolishContact = Date()
            return true
        }
        guard due else { return }
        let system = Self.polishPrompt(p, tone: PromptV1.toneCategory(forBundleID: context.targetAppBundleID))
        let client = OpenAIClient(apiKey: p.llm.key, session: session(forProviderId: p.llm.providerId))
        Task.detached(priority: .utility) {
            let started = Date()
            do {
                try await client.warmUp(system: system, config: p.llm.config)
                Log.transcription.notice("LLM warm-up in \(Self.elapsed(since: started), privacy: .public)")
            } catch {
                Log.transcription.notice("LLM warm-up failed (\(String(describing: error), privacy: .public))")
            }
        }
    }

    private static func polishPrompt(_ p: Pipeline, tone: PromptV1.ToneCategory) -> String {
        PromptV1.cleanupPrompt(tone: tone, activePromptText: p.activePromptText,
                               vocabulary: p.vocabulary, spellings: p.spellings)
    }

    // MARK: - Stages (shared by the batch path and LiveTranscriber)

    func piece(pcm: Data, pipeline p: Pipeline, tone: PromptV1.ToneCategory, known: Piece? = nil,
               shouldPolish: @Sendable () -> Bool = { true },
               onRaw: @Sendable (String) -> Void = { _ in }) async throws -> Piece {
        try await piece(wav: WAVEncoder.wav(pcm16kMono: pcm), seconds: SpeechSegmenter.seconds(pcm.count),
                        pipeline: p, tone: tone, known: known, shouldPolish: shouldPolish, onRaw: onRaw)
    }

    /// Audio → text. `onRaw` fires as soon as the words are known; `shouldPolish`
    /// is asked after that, so a pass the user has talked past stops there. `known`:
    /// an earlier answer, taken as is when the words turn out the same.
    private func piece(wav: Data, seconds: Double, pipeline p: Pipeline, tone: PromptV1.ToneCategory, known: Piece? = nil,
                       shouldPolish: @Sendable () -> Bool = { true },
                       onRaw: @Sendable (String) -> Void = { _ in }) async throws -> Piece {
        if p.oneStep {
            do {
                let text = try await oneStepText(wav: wav, seconds: seconds, pipeline: p, tone: tone)
                onRaw(text)
                // ponytail: no raw reference in one-step — raw == cleaned, so the
                // history diff is empty and ValidationGate can't run; plausibleLength
                // is the only guard. Ask for {raw, clean} JSON if that proves too weak.
                return Piece(raw: text, cleaned: text, modelID: p.oneStepModelID)
            } catch let error as TranscriptionError where p.asrReady && Self.shouldFallBack(error) {
                // Two-step is the safety net: same audio, separate ASR model.
                Log.transcription.notice("One-step failed (\(String(describing: error), privacy: .public)); falling back to two-step")
                resetConnections(forProviderId: p.llm.providerId)
            }
        }
        let raw = try await asrText(wav: wav, seconds: seconds, pipeline: p)
        guard !raw.isEmpty else { throw TranscriptionError.emptyTranscript }
        onRaw(raw)
        if let known, known.raw == raw { return known }
        let polished = p.cleanupEnabled && shouldPolish() ? try await polish(raw: raw, pipeline: p, tone: tone) : nil
        try Task.checkCancellation()
        return Piece(raw: raw, cleaned: polished ?? raw, modelID: polished == nil ? p.twoStepModelID : p.polishedModelID)
    }

    /// Joins the pieces into the dictation. Throws when nobody spoke.
    func result(_ pieces: [Piece], pipeline p: Pipeline) throws -> TranscriptionResult {
        guard !pieces.isEmpty else { throw TranscriptionError.emptyTranscript }
        return TranscriptionResult(
            rawTranscript: Self.join(pieces.map(\.raw)),
            cleanedTranscript: ReplacementEngine.apply(p.rules, to: Self.join(pieces.map(\.cleaned))),
            // The polished one if any piece was: "asr+llm" is the longer name.
            modelID: pieces.map(\.modelID).max { $0.count < $1.count }!)
    }

    /// A space between pieces, except next to Chinese or Japanese text.
    static func join(_ texts: [String]) -> String {
        func isCJK(_ c: Character?) -> Bool {
            guard let scalar = c?.unicodeScalars.first else { return true } // nothing to separate
            return scalar.properties.isIdeographic || (0x3000...0x30FF).contains(scalar.value)
                || (0xFF00...0xFFEF).contains(scalar.value)
        }
        return texts.reduce(into: "") { joined, text in
            joined += (isCJK(joined.last) || isCJK(text.first) ? "" : " ") + text
        }
    }

    /// The ASR model's transcript, trimmed (may be empty).
    func asrText(wav: Data, seconds: Double, pipeline p: Pipeline) async throws -> String {
        let started = Date()
        let response = try await withOneRetry(providerId: p.asr.providerId) { [self] in
            try await OpenAIClient(apiKey: p.asr.key, session: session(forProviderId: p.asr.providerId))
                .transcribe(wavData: wav, config: p.asr.config, vocabulary: p.vocabulary,
                            deadline: TimeoutPolicy.overallDeadline(audioDuration: seconds))
        }
        var text = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isVocabularyEcho(text, of: p.vocabulary) {
            Log.transcription.notice("ASR recited the vocabulary hint; treating it as no speech")
            text = ""
        }
        Log.transcription.notice("ASR \(String(format: "%.1f", seconds), privacy: .public)s audio in \(Self.elapsed(since: started), privacy: .public) (\(text.count) chars)")
        return text
    }

    /// Given no speech, ASR models recite the hint they were sent. Three or more
    /// terms, nothing else, in the dictionary's own order: nobody dictated that.
    static func isVocabularyEcho(_ text: String, of vocabulary: [String]) -> Bool {
        func key(_ s: some StringProtocol) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let said = text.split(whereSeparator: { ",，、\n".contains($0) }).map(key).filter { !$0.isEmpty }
        let terms = vocabulary.map(key)
        guard said.count >= 3, terms.count >= said.count else { return false }
        return (0...(terms.count - said.count)).contains { Array(terms[$0..<($0 + said.count)]) == said }
    }

    /// One-step: the chat model hears the audio and returns polished text.
    /// Throws `.emptyTranscript` for no speech, `.badRequest(replyNotTranscript)`
    /// when the output is too long to be a transcript of this audio.
    func oneStepText(wav: Data, seconds: Double, pipeline p: Pipeline, tone: PromptV1.ToneCategory) async throws -> String {
        let system = PromptV1.cleanupPrompt(audio: true, tone: tone, activePromptText: p.activePromptText,
                                            vocabulary: p.vocabulary, spellings: p.spellings)
        let client = OpenAIClient(apiKey: p.llm.key, session: session(forProviderId: p.llm.providerId))
        // The model hears the audio AND writes, so it gets both budgets.
        let response = try await client.transcribeAndClean(
            wavData: wav, system: system, config: p.llm.config,
            maxTokens: Self.outputTokenBudget(chars: Self.maxTranscriptChars(durationSeconds: seconds)),
            deadline: TimeoutPolicy.overallDeadline(audioDuration: seconds) + TimeoutPolicy.cleanup)
        let text = ValidationGate.stripArtifacts(response)
        guard !text.isEmpty else { throw TranscriptionError.emptyTranscript }
        guard Self.plausibleLength(text, durationSeconds: seconds) else {
            throw TranscriptionError.badRequest(Self.replyNotTranscript)
        }
        return text
    }

    /// The LLM polish pass. nil = keep the raw transcript (LLM unreachable,
    /// failed, or rejected by the ValidationGate). Only cancellation throws.
    func polish(raw: String, pipeline p: Pipeline, tone: PromptV1.ToneCategory) async throws -> String? {
        guard p.llmReady else {
            Log.transcription.info("LLM endpoint missing; skipping text cleanup")
            return nil
        }
        let started = Date()
        do {
            let response = try await OpenAIClient(apiKey: p.llm.key, session: session(forProviderId: p.llm.providerId))
                .cleanup(system: Self.polishPrompt(p, tone: tone), transcript: raw, config: p.llm.config,
                         maxTokens: Self.outputTokenBudget(chars: raw.count),
                         maxLetters: ValidationGate.letterLimit(raw: raw), deadline: TimeoutPolicy.cleanup)
            lock.withLock { lastPolishContact = Date() }
            Log.transcription.notice("LLM polish in \(Self.elapsed(since: started), privacy: .public)")
            let candidate = ValidationGate.stripArtifacts(response)
            let verdict = ValidationGate.validate(raw: raw, cleaned: candidate)
            if verdict.accepted { return candidate }
            Log.transcription.notice("LLM polish rejected by gate (\(String(describing: verdict), privacy: .public)); keeping raw")
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // An aborted request surfaces as a URL error, not a CancellationError.
            try Task.checkCancellation()
            Log.transcription.notice("LLM polish unusable after \(Self.elapsed(since: started), privacy: .public) (\(String(describing: error), privacy: .public)); keeping raw")
            return nil
        }
    }

    static func elapsed(since start: Date) -> String {
        String(format: "%.2fs", Date().timeIntervalSince(start))
    }

    /// Network blips and timeouts drop a possibly dead keep-alive socket and
    /// retry once; every other error is permanent for this request.
    private func withOneRetry<T>(providerId: String, _ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as TranscriptionError {
            switch error {
            case .network, .timeout:
                resetConnections(forProviderId: providerId)
                try await Task.sleep(nanoseconds: 500_000_000)
                return try await operation()
            default: throw error
            }
        }
    }

    static let replyNotTranscript = "Model replied instead of transcribing"

    /// One-step errors worth a second try through the separate ASR model.
    /// Config errors (auth, unknown model, 400 "audio not supported") are NOT —
    /// the user must see those, or one-step silently never works.
    static func shouldFallBack(_ error: TranscriptionError) -> Bool {
        switch error {
        case .network, .timeout, .rateLimitedTransient: return true
        case .badRequest(let message): return message == replyNotTranscript
        default: return false
        }
    }

    /// Answer-mode guard for one-step, where there is no raw transcript to diff
    /// against. ponytail: a length ceiling only (~30 chars/s of speech + slack);
    /// catches long replies, not short ones.
    static func plausibleLength(_ text: String, durationSeconds: Double) -> Bool {
        text.count <= maxTranscriptChars(durationSeconds: durationSeconds)
    }

    /// The longest text a dictation of this length can plausibly produce.
    static func maxTranscriptChars(durationSeconds: Double) -> Int {
        Int(80 + durationSeconds * 30)
    }

    /// Output token cap for a cleaned text of about `chars` characters: CJK runs
    /// ~1 token per character, so 2× plus headroom covers any faithful cleanup
    /// and still stops a reply that turned into an answer.
    static func outputTokenBudget(chars: Int) -> Int {
        chars * 2 + 64
    }
}
