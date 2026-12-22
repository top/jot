import Foundation

/// Live transcription over plain OpenAI-compatible batch endpoints: the stream
/// is cut at the speaker's pauses (`SpeechSegmenter`) and each segment is
/// transcribed while the user keeps talking. Key-up then only waits for the last
/// segment (plus the polish pass), and the HUD shows text as segments land.
///
/// - Two-step: segments go to the ASR model; with polish on, the joined raw
///   text gets ONE polish pass at the end (so cross-segment self-corrections
///   still collapse), and the coordinator animates raw → polished.
/// - One-step: segments go to the audio chat model and come back polished; the
///   partials already are the final text, so there is no edit to animate.
///
/// Reliability contract (`LiveTranscribing.finish`): any failed segment, a
/// byte-count mismatch, or a timeout returns nil, and the coordinator uploads
/// the full recording through the ordinary batch path. The CAF on disk is the
/// source of truth; this type only ever makes things faster.
public final class SegmentedLiveTranscriber: LiveTranscribing, @unchecked Sendable {
    private let service: OpenAITranscriptionService
    private let pipeline: OpenAITranscriptionService.Pipeline
    private let tone: PromptV1.ToneCategory

    private let lock = NSLock()
    private var segmenter: SpeechSegmenter
    private var closed = false
    /// Audio handed to the worker and not yet transcribed — sizes finish()'s wait.
    private var pendingSeconds = 0.0

    private let segmentSink: AsyncStream<Data>.Continuation
    private let partialSink: AsyncStream<String>.Continuation
    public let partials: AsyncStream<String>
    /// Joined segment texts, or nil when any segment failed (or cancelled).
    private var worker: Task<[String]?, Never>!

    /// nil when the configured path is not usable — dictation then simply runs
    /// the batch path, which reports the configuration problem properly.
    public static func make(service: OpenAITranscriptionService, context: DictationContext,
                            segmenter: SpeechSegmenter = SpeechSegmenter()) -> SegmentedLiveTranscriber? {
        let pipeline = service.pipeline()
        guard pipeline.isReady else { return nil }
        return SegmentedLiveTranscriber(service: service, pipeline: pipeline, context: context, segmenter: segmenter)
    }

    init(service: OpenAITranscriptionService, pipeline: OpenAITranscriptionService.Pipeline,
         context: DictationContext, segmenter: SpeechSegmenter) {
        self.service = service
        self.pipeline = pipeline
        self.tone = PromptV1.toneCategory(forBundleID: context.targetAppBundleID)
        self.segmenter = segmenter
        let (segments, segmentSink) = AsyncStream<Data>.makeStream()
        (partials, partialSink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.segmentSink = segmentSink
        // Started here, not in begin(): enqueue() can run before begin's Task does.
        worker = Task { [service, pipeline, tone, partialSink, weak self] in
            var texts: [String] = []
            for await pcm in segments {
                let seconds = SpeechSegmenter.seconds(pcm.count)
                do {
                    let text = try await Self.transcribe(pcm, seconds: seconds, service: service,
                                                         pipeline: pipeline, tone: tone)
                    if !text.isEmpty {
                        texts.append(text)
                        partialSink.yield(Self.join(texts))
                    }
                } catch {
                    Log.transcription.notice("live segment \(texts.count + 1) failed (\(String(describing: error), privacy: .public)) — will upload the full recording")
                    return nil
                }
                self?.withLock { self?.pendingSeconds -= seconds }
            }
            return Task.isCancelled ? nil : texts
        }
    }

    public func begin() async throws {}

    public nonisolated func enqueue(_ pcm: Data) {
        let ready: [Data] = withLock {
            guard !closed else { return [] }
            let segments = segmenter.append(pcm)
            for segment in segments { pendingSeconds += SpeechSegmenter.seconds(segment.count) }
            return segments
        }
        for segment in ready { segmentSink.yield(segment) }
    }

    public func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
        let started = Date()
        let (tail, totalBytes, pending): (Data?, Int64, Double) = withLock {
            closed = true
            let tail = segmenter.flush()
            if let tail { pendingSeconds += SpeechSegmenter.seconds(tail.count) }
            return (tail, segmenter.totalBytes, pendingSeconds)
        }
        if let tail { segmentSink.yield(tail) }
        segmentSink.finish()
        defer { partialSink.finish() }

        // Text alone can't reveal a missing chunk; arithmetic can.
        guard totalBytes == framesWritten * 2 else {
            Log.transcription.notice("live stream incomplete (\(totalBytes)B vs \(framesWritten * 2)B on disk) — uploading instead")
            worker.cancel()
            return nil
        }

        var budget = max(deadline, TimeoutPolicy.overallDeadline(audioDuration: pending))
        if pipeline.oneStep { budget += OpenAITranscriptionService.cleanupDeadline(for: pipeline.llm.config) }
        let worker = self.worker!
        // Waiting must not outlive the wait: a timeout or an Esc cancels the
        // in-flight segment requests too. (try? flattens: timeout and a failed
        // segment both arrive as nil.)
        guard let texts = try? await OpenAIClient.withDeadline(seconds: budget, {
            await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        }) else {
            worker.cancel()
            return nil
        }
        let raw = Self.join(texts)
        // All-silence: let the batch path make the empty-transcript call.
        guard !raw.isEmpty, !Task.isCancelled else { return nil }
        Log.transcription.notice("live: \(texts.count) segments, tail wait \(OpenAITranscriptionService.elapsed(since: started), privacy: .public)")

        if pipeline.oneStep {
            return service.result(raw: raw, cleaned: raw, modelID: pipeline.oneStepModelID, pipeline: pipeline)
        }
        guard pipeline.cleanupEnabled else {
            return service.result(raw: raw, cleaned: raw, modelID: pipeline.twoStepModelID, pipeline: pipeline)
        }
        let polished: String?
        do {
            polished = try await service.polish(raw: raw, pipeline: pipeline, tone: tone)
        } catch {
            return nil // cancelled — the coordinator discards the session anyway
        }
        return service.result(raw: raw, cleaned: polished ?? raw,
                              modelID: polished == nil ? pipeline.twoStepModelID : pipeline.polishedModelID,
                              pipeline: pipeline)
    }

    public func abort() async {
        withLock { closed = true }
        worker.cancel()
        segmentSink.finish()
        partialSink.finish()
    }

    private static func transcribe(_ pcm: Data, seconds: Double, service: OpenAITranscriptionService,
                                   pipeline: OpenAITranscriptionService.Pipeline,
                                   tone: PromptV1.ToneCategory) async throws -> String {
        let wav = WAVEncoder.wav(pcm16kMono: pcm)
        guard pipeline.oneStep else {
            return try await service.asrText(wav: wav, seconds: seconds, pipeline: pipeline)
        }
        do {
            return try await service.oneStepText(wav: wav, seconds: seconds, pipeline: pipeline, tone: tone)
        } catch TranscriptionError.emptyTranscript {
            return "" // a breath or a cough, not a failure
        }
    }

    /// Joins segment texts. CJK runs get no space; a CJK segment that ended
    /// without punctuation gets a "，" — the cut was at a pause, which in
    /// speech is almost always a clause boundary.
    static func join(_ texts: [String]) -> String {
        texts.reduce("") { joined, next in
            guard let last = joined.last, let first = next.first else { return joined + next }
            if isCJK(last) && isCJK(first) { return joined + "，" + next }
            if isCJK(first) && (last.isPunctuation || isCJK(last)) { return joined + next }
            return joined + " " + next
        }
    }

    static func isCJK(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first else { return false }
        return scalar.properties.isIdeographic || (0x3040...0x30FF).contains(scalar.value)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
