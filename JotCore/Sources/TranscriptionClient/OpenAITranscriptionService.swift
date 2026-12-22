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

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let startTime = Date()
        // Snapshot all settings once so a concurrent Settings edit mid-request
        // cannot mix providers, models, or misreport modelID at completion.
        let snapshotProviders = settings.providers
        let snapshotConfig = settings.apiConfig
        let snapshotASRProviderID = settings.asrProviderId
        let snapshotLLMProviderID = settings.llmProviderId
        let snapshotOneStep = settings.oneStepAudioChat && !snapshotConfig.llmModel.isEmpty
        let snapshotCleanupEnabled = settings.smartCleanupPassEnabled && !snapshotConfig.llmModel.isEmpty
        let snapshotActivePromptText = settings.activePromptText

        let asrProvider = snapshotProviders.first { $0.id == snapshotASRProviderID } ?? snapshotProviders.first
        let asrModel = snapshotConfig.asrModel
        let asrProviderId = asrProvider?.id ?? "default"
        let asrConfig = OpenAIConfig(baseURL: asrProvider?.baseURL ?? snapshotConfig.baseURL, asrModel: asrModel)
        let asrKey = apiKeyResolver(asrProviderId) ?? ""
        let asrReady = asrConfig.isConfigured && !asrKey.isEmpty

        let llmProvider = snapshotProviders.first { $0.id == snapshotLLMProviderID } ?? snapshotProviders.first
        let llmModel = snapshotConfig.llmModel
        let llmProviderId = llmProvider?.id ?? "default"
        let llmConfig = OpenAIConfig(
            baseURL: llmProvider?.baseURL ?? snapshotConfig.baseURL,
            asrModel: asrModel,
            llmModel: llmModel,
            llmThinkingEnabled: snapshotConfig.llmThinkingEnabled,
            llmThinkingControl: snapshotConfig.llmThinkingControl
        )
        let llmKey = apiKeyResolver(llmProviderId) ?? ""
        let llmReady = llmConfig.endpoint != nil && !llmKey.isEmpty

        guard snapshotOneStep ? llmReady : asrReady else { throw TranscriptionError.auth }
        Log.transcription.info("Pipeline start: oneStep=\(snapshotOneStep), asrProvider=\(asrProviderId, privacy: .public), asrModel=\(asrModel, privacy: .public), cleanupEnabled=\(snapshotCleanupEnabled)")

        let wavURL = audioURL.deletingLastPathComponent().appendingPathComponent("audio.wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let encoded = try WAVEncoder.encode(cafURL: audioURL, wavURL: wavURL)
        let audio = try Data(contentsOf: encoded.url)
        let dictionary = DictionaryStore()
        let vocabulary = dictionary.sanitizedVocabulary()
        let spellings = dictionary.spellings()
        let rules = dictionary.replacementRules()
        let deadline = TimeoutPolicy.overallDeadline(audioDuration: durationSeconds)
        let tone = PromptV1.toneCategory(forBundleID: context.targetAppBundleID)

        if snapshotOneStep {
            let prompt = PromptV1.cleanupPrompt(raw: nil, tone: tone, activePromptText: snapshotActivePromptText,
                                                vocabulary: vocabulary, spellings: spellings)
            let client = OpenAIClient(apiKey: llmKey, session: session(forProviderId: llmProviderId))
            do {
                // The model hears the audio AND reads the prompt, so it needs the
                // ASR budget plus the cleanup budget.
                let response = try await client.transcribeAndClean(
                    wavData: audio, prompt: prompt, config: llmConfig,
                    deadline: deadline + Self.cleanupDeadline(for: llmConfig))
                let text = ValidationGate.stripArtifacts(response).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw TranscriptionError.emptyTranscript }
                guard Self.plausibleLength(text, durationSeconds: durationSeconds) else {
                    throw TranscriptionError.badRequest(Self.replyNotTranscript)
                }
                Log.transcription.info("One-step completed in \(String(format: "%.2f", Date().timeIntervalSince(startTime)))s")
                // ponytail: no raw reference in one-step — raw == cleaned, so the
                // history diff is empty and ValidationGate can't run; plausibleLength
                // is the only guard. Ask for {raw, clean} JSON if that proves too weak.
                return TranscriptionResult(rawTranscript: text,
                                           cleanedTranscript: ReplacementEngine.apply(rules, to: text),
                                           modelID: llmModel)
            } catch let error as TranscriptionError where asrReady && Self.shouldFallBack(error) {
                // Two-step is the safety net: same audio, separate ASR model.
                Log.transcription.info("One-step failed; falling back to two-step pipeline")
                resetConnections(forProviderId: llmProviderId)
            }
        }

        let asrStartTime = Date()
        var raw = try await withOneRetry(providerId: asrProviderId) { [self] in
            try await OpenAIClient(apiKey: asrKey, session: session(forProviderId: asrProviderId))
                .transcribe(wavData: audio, config: asrConfig, vocabulary: vocabulary, deadline: deadline)
        }
        let asrDuration = Date().timeIntervalSince(asrStartTime)
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw TranscriptionError.emptyTranscript }
        Log.transcription.info("ASR finished in \(String(format: "%.2f", asrDuration))s (\(raw.count) chars)")

        var cleaned = raw
        var polished = false
        if snapshotCleanupEnabled && llmReady {
            let llmStartTime = Date()
            Log.transcription.info("Starting text polish pass (LLM): model=\(llmModel, privacy: .public)")
            let llmClient = OpenAIClient(apiKey: llmKey, session: session(forProviderId: llmProviderId))
            let prompt = PromptV1.cleanupPrompt(raw: raw, tone: tone, activePromptText: snapshotActivePromptText,
                                                vocabulary: vocabulary, spellings: spellings)
            do {
                let response = try await llmClient.cleanup(prompt: prompt, config: llmConfig, deadline: Self.cleanupDeadline(for: llmConfig))
                let candidate = ValidationGate.stripArtifacts(response)
                if ValidationGate.validate(raw: raw, cleaned: candidate).accepted {
                    cleaned = candidate
                    polished = true
                } else if settings.recordGateTrip() >= 3 {
                    settings.setSmartCleanupPass(false)
                    NotificationCenter.default.post(name: .gtSmartFormattingAutoDegraded, object: nil)
                }
                Log.transcription.info("LLM polish completed in \(String(format: "%.2f", Date().timeIntervalSince(llmStartTime)))s")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Log.transcription.info("Text cleanup unavailable; using original transcript")
            }
        } else if snapshotCleanupEnabled {
            Log.transcription.info("LLM provider key or endpoint missing; skipping text cleanup")
        }

        try Task.checkCancellation()
        Log.transcription.info("Pipeline completed in \(String(format: "%.2f", Date().timeIntervalSince(startTime)))s")

        return TranscriptionResult(
            rawTranscript: raw,
            cleanedTranscript: ReplacementEngine.apply(rules, to: cleaned),
            modelID: polished ? "\(asrModel)+\(llmModel)" : asrModel
        )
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
        Double(text.count) <= 80 + durationSeconds * 30
    }
}
