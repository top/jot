import Foundation

public final class OpenAITranscriptionService: TranscriptionServicing, @unchecked Sendable {
    private let settings: SettingsStore
    private let apiKeyResolver: @Sendable (String) -> String?
    private let injectedSession: URLSession?
    private let lock = NSLock()
    private var sessionsByProvider: [String: URLSession] = [:]

    static func cleanupDeadline(for config: OpenAIConfig) -> TimeInterval {
        60
    }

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

        var asrReady: Bool { asr.config.isConfigured && !asr.key.isEmpty }
        var llmReady: Bool { llm.config.endpoint != nil && !llm.key.isEmpty }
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

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let startTime = Date()
        let p = pipeline()
        guard p.isReady else { throw TranscriptionError.auth }
        Log.transcription.info("Pipeline start: oneStep=\(p.oneStep), asrProvider=\(p.asr.providerId, privacy: .public), asrModel=\(p.asr.config.asrModel, privacy: .public), cleanupEnabled=\(p.cleanupEnabled)")

        let wavURL = audioURL.deletingLastPathComponent().appendingPathComponent("audio.wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let encoded = try WAVEncoder.encode(cafURL: audioURL, wavURL: wavURL)
        let audio = try Data(contentsOf: encoded.url)
        let tone = PromptV1.toneCategory(forBundleID: context.targetAppBundleID)

        if p.oneStep {
            do {
                let text = try await oneStepText(wav: audio, seconds: durationSeconds, pipeline: p, tone: tone)
                Log.transcription.notice("One-step completed in \(Self.elapsed(since: startTime), privacy: .public)")
                // ponytail: no raw reference in one-step — raw == cleaned, so the
                // history diff is empty and ValidationGate can't run; plausibleLength
                // is the only guard. Ask for {raw, clean} JSON if that proves too weak.
                return result(raw: text, cleaned: text, modelID: p.oneStepModelID, pipeline: p)
            } catch let error as TranscriptionError where p.asrReady && Self.shouldFallBack(error) {
                // Two-step is the safety net: same audio, separate ASR model.
                Log.transcription.notice("One-step failed (\(String(describing: error), privacy: .public)); falling back to two-step")
                resetConnections(forProviderId: p.llm.providerId)
            }
        }

        let raw = try await asrText(wav: audio, seconds: durationSeconds, pipeline: p)
        guard !raw.isEmpty else { throw TranscriptionError.emptyTranscript }
        let polished = p.cleanupEnabled ? try await polish(raw: raw, pipeline: p, tone: tone) : nil
        try Task.checkCancellation()
        Log.transcription.notice("Pipeline completed in \(Self.elapsed(since: startTime), privacy: .public)")
        return result(raw: raw, cleaned: polished ?? raw,
                      modelID: polished == nil ? p.twoStepModelID : p.polishedModelID, pipeline: p)
    }

    // MARK: - Stages (shared by the batch path and SegmentedLiveTranscriber)

    func result(raw: String, cleaned: String, modelID: String, pipeline p: Pipeline) -> TranscriptionResult {
        TranscriptionResult(rawTranscript: raw, cleanedTranscript: ReplacementEngine.apply(p.rules, to: cleaned), modelID: modelID)
    }

    /// The ASR model's transcript, trimmed (may be empty).
    func asrText(wav: Data, seconds: Double, pipeline p: Pipeline) async throws -> String {
        let started = Date()
        let response = try await withOneRetry(providerId: p.asr.providerId) { [self] in
            try await OpenAIClient(apiKey: p.asr.key, session: session(forProviderId: p.asr.providerId))
                .transcribe(wavData: wav, config: p.asr.config, vocabulary: p.vocabulary,
                            deadline: TimeoutPolicy.overallDeadline(audioDuration: seconds))
        }
        let text = response.trimmingCharacters(in: .whitespacesAndNewlines)
        Log.transcription.notice("ASR \(String(format: "%.1f", seconds), privacy: .public)s audio in \(Self.elapsed(since: started), privacy: .public) (\(text.count) chars)")
        return text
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
            deadline: TimeoutPolicy.overallDeadline(audioDuration: seconds) + Self.cleanupDeadline(for: p.llm.config))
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
            Log.transcription.info("LLM provider key or endpoint missing; skipping text cleanup")
            return nil
        }
        let started = Date()
        let system = PromptV1.cleanupPrompt(tone: tone, activePromptText: p.activePromptText,
                                            vocabulary: p.vocabulary, spellings: p.spellings)
        do {
            let response = try await OpenAIClient(apiKey: p.llm.key, session: session(forProviderId: p.llm.providerId))
                .cleanup(system: system, transcript: raw, config: p.llm.config,
                         maxTokens: Self.outputTokenBudget(chars: raw.count), deadline: Self.cleanupDeadline(for: p.llm.config))
            Log.transcription.notice("LLM polish in \(Self.elapsed(since: started), privacy: .public)")
            let candidate = ValidationGate.stripArtifacts(response)
            let verdict = ValidationGate.validate(raw: raw, cleaned: candidate)
            if verdict.accepted { return candidate }
            Log.transcription.notice("LLM polish rejected by gate (\(String(describing: verdict), privacy: .public)); keeping raw")
            if settings.recordGateTrip() >= 3 {
                settings.setSmartCleanupPass(false)
                NotificationCenter.default.post(name: .gtSmartFormattingAutoDegraded, object: nil)
            }
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Log.transcription.info("Text cleanup unavailable; using original transcript")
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
