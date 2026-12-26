import Foundation

/// Live PREVIEW over plain OpenAI-compatible batch endpoints: the stream is cut
/// at the speaker's pauses (`SpeechSegmenter`) and each segment is transcribed
/// while the user keeps talking, so the HUD bubble shows words as they land.
///
/// Preview only — the segment texts never become the dictation. A clip cut at
/// a mid-sentence pause comes back as a closed sentence ("就是。当前。"), and no
/// joining rule can restore what the model never heard. The final text comes
/// from the whole recording through the ordinary batch path (one ASR call over
/// the full audio, then one polish), which hears every sentence whole.
public final class SegmentedLiveTranscriber: LiveTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var segmenter: SpeechSegmenter
    private var closed = false

    private let segmentSink: AsyncStream<Data>.Continuation
    private let partialSink: AsyncStream<String>.Continuation
    public let partials: AsyncStream<String>
    private var worker: Task<Void, Never>!

    /// nil when the configured path is not usable — dictation then simply runs
    /// without a preview, and the batch path reports the configuration problem.
    public static func make(service: OpenAITranscriptionService, context: DictationContext,
                            segmenter: SpeechSegmenter = SpeechSegmenter()) -> SegmentedLiveTranscriber? {
        let pipeline = service.pipeline()
        guard pipeline.isReady else { return nil }
        return SegmentedLiveTranscriber(service: service, pipeline: pipeline, context: context, segmenter: segmenter)
    }

    init(service: OpenAITranscriptionService, pipeline: OpenAITranscriptionService.Pipeline,
         context: DictationContext, segmenter: SpeechSegmenter) {
        let tone = PromptV1.toneCategory(forBundleID: context.targetAppBundleID)
        self.segmenter = segmenter
        let (segments, segmentSink) = AsyncStream<Data>.makeStream()
        (partials, partialSink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.segmentSink = segmentSink
        worker = Task { [partialSink] in
            var texts: [String] = []
            for await pcm in segments {
                guard !Task.isCancelled else { return }
                do {
                    let text = try await Self.transcribe(pcm, seconds: SpeechSegmenter.seconds(pcm.count),
                                                         service: service, pipeline: pipeline, tone: tone)
                    if !text.isEmpty {
                        texts.append(text)
                        partialSink.yield(texts.joined(separator: " "))
                    }
                } catch {
                    // A missed preview costs nothing: the final text never came from here.
                    Log.transcription.notice("live preview segment failed (\(String(describing: error), privacy: .public))")
                }
            }
        }
    }

    public nonisolated func enqueue(_ pcm: Data) {
        let ready: [Data] = withLock {
            guard !closed else { return [] }
            return segmenter.append(pcm)
        }
        for segment in ready { segmentSink.yield(segment) }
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

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
