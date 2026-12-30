import Foundation

/// Recognises a dictation while it is being spoken, over plain OpenAI-compatible
/// batch endpoints. One mechanism feeds both the HUD bubble and the result:
///
/// - The **window** is all audio since the last piece. It is always recognised
///   WHOLE, never in clips: a clip cut at a mid-sentence pause comes back as a
///   closed sentence ("就是。当前。") that no joining rule can repair.
/// - A **pass** recognises the window as it stands: every few seconds for the
///   bubble, and at every pause — then with the polish too, because the pause may
///   be the end. `finish` takes that pass if nothing was said after it.
/// - A **piece** is a window that reached 45s and then a pause. Its text is
///   final, so the wait after key-up never grows with the recording.
public final class LiveTranscriber: LiveTranscribing, @unchecked Sendable {
    /// Quiet this long may be the end of the dictation.
    static let pauseSeconds = 0.4
    /// New audio before the bubble refreshes mid-speech; grows with the window
    /// so a long one does not keep the server busy.
    static func refreshSeconds(window: Double) -> Double { max(3, window / 8) }

    private final class Pass {
        let atPause: Bool
        var task: Task<OpenAITranscriptionService.Piece, Error>!
        /// Speech went on: this pass may still update the bubble, nothing else.
        var overtaken = false
        /// Something was heard since that might have been a quiet word: its text
        /// cannot be the result, though its polish still fits an equal text.
        var stale = false
        var heard = false
        var done = false
        /// Set once its window became final: the piece it speaks for.
        var piece: Int?
        init(atPause: Bool) { self.atPause = atPause }
    }

    private let service: OpenAITranscriptionService
    private let pipeline: OpenAITranscriptionService.Pipeline
    private let tone: PromptV1.ToneCategory
    public let partials: AsyncStream<String>
    private let partialSink: AsyncStream<String>.Continuation

    private let lock = NSLock()
    // All guarded by `lock`.
    private var segmenter = SpeechSegmenter(config: .finalPieces)
    private var pieces: [Task<OpenAITranscriptionService.Piece, Error>] = []
    private var pieceTexts: [String] = []
    private var windowText = ""
    private var pass: Pass?
    private var bytesHeard: Int64 = 0
    private var bytesSincePass = 0
    private var speechSincePass = false
    /// Audio since the last chunk that was not surely quiet, and how many of
    /// those came in a row.
    private var surelyQuietBytes = 0
    private var unsureChunks = 0
    /// The last finished pass with a polish, for a later one with the same words.
    private var polished: OpenAITranscriptionService.Piece?
    private var closed = false
    private var aborted = false

    /// nil when the configured path is not usable — the batch path then reports
    /// the configuration problem.
    public static func make(service: OpenAITranscriptionService, context: DictationContext) -> LiveTranscriber? {
        let pipeline = service.pipeline()
        guard pipeline.isReady else { return nil }
        return LiveTranscriber(service: service, pipeline: pipeline, context: context)
    }

    init(service: OpenAITranscriptionService, pipeline: OpenAITranscriptionService.Pipeline, context: DictationContext) {
        self.service = service
        self.pipeline = pipeline
        tone = PromptV1.toneCategory(forBundleID: context.targetAppBundleID)
        (partials, partialSink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public nonisolated func enqueue(_ pcm: Data) {
        lock.withLock {
            guard !closed else { return }
            bytesHeard += Int64(pcm.count)
            bytesSincePass += pcm.count
            let ready = segmenter.append(pcm)
            if segmenter.lastChunkWasSpeech { speechSincePass = true }
            surelyQuietBytes = segmenter.lastChunkWasSurelyQuiet ? surelyQuietBytes + pcm.count : 0
            unsureChunks = segmenter.lastChunkWasSurelyQuiet ? 0 : unsureChunks + 1
            if let pass, !pass.overtaken {
                if segmenter.lastChunkWasSpeech {
                    pass.overtaken = true
                    pass.stale = true
                    if pass.heard { pass.task.cancel() } // only its polish is left
                } else if unsureChunks >= 2 {
                    // Might be a word the pass did not hear. (One 0.1s blip below
                    // the speech level is the room.) The pass is repeated below.
                    pass.stale = true
                }
            }
            // Cut right here: a pass that is hearing this very window goes on as the piece.
            for window in ready { commit(window, passCoversIt: segmenter.buffer.isEmpty) }
            startPassIfDue()
        }
    }

    public var isPaused: Bool {
        lock.withLock { !closed && segmenter.silentSeconds >= Self.pauseSeconds }
    }

    public func finish(frames: Int64) async throws -> TranscriptionResult? {
        let started = Date()
        let work: (tasks: [Task<OpenAITranscriptionService.Piece, Error>], reused: Bool)? = lock.withLock {
            guard !closed, bytesHeard == frames * 2 else { return nil }
            closed = true
            // The newest chunk may be the start of a word: no blip exemption there.
            if let pass, pass.atPause, !pass.stale, unsureChunks == 0 { return (pieces + [pass.task], true) }
            pass?.task.cancel()
            pass = nil
            if segmenter.bufferMayHaveSpeech { commit(segmenter.buffer, passCoversIt: false) }
            return (pieces, false)
        }
        guard let work else { return nil }
        var texts: [OpenAITranscriptionService.Piece] = []
        for task in work.tasks {
            do {
                texts.append(try await task.value)
            } catch TranscriptionError.emptyTranscript {
                continue // a stretch without speech
            } catch {
                if lock.withLock({ aborted }) { throw CancellationError() }
                Log.transcription.notice("live recognition failed (\(String(describing: error), privacy: .public)); using the recording")
                return nil
            }
        }
        let result = try service.result(texts, pipeline: pipeline)
        Log.transcription.notice("Live finished in \(OpenAITranscriptionService.elapsed(since: started), privacy: .public) (pieces=\(work.tasks.count), \(work.reused ? "ready at the pause" : "tail recognised", privacy: .public))")
        return result
    }

    public func abort() async {
        lock.withLock {
            closed = true
            aborted = true
            pass?.task.cancel()
            pieces.forEach { $0.cancel() }
        }
        partialSink.finish()
    }

    // MARK: - Under the lock

    /// `window` is final audio: recognise it for good.
    private func commit(_ window: Data, passCoversIt: Bool) {
        let covering = pass.flatMap { passCoversIt && $0.atPause && !$0.stale && unsureChunks == 0 ? $0 : nil }
        if covering == nil { pass?.task.cancel() }
        pass = nil
        bytesSincePass = segmenter.buffer.count
        speechSincePass = segmenter.lastChunkWasSpeech
        let index = pieces.count
        let known = polished
        polished = nil
        pieceTexts.append(windowText) // the last guess stands in until the piece answers
        windowText = ""
        if let covering {
            covering.piece = index
            pieces.append(covering.task)
            return
        }
        pieces.append(Task { [service, pipeline, tone] in
            try await service.piece(pcm: window, pipeline: pipeline, tone: tone, known: known, onRaw: { [weak self] text in
                self?.show { $0.pieceTexts[index] = text }
            })
        })
    }

    private func startPassIfDue() {
        guard pass == nil || pass!.done || (pass!.overtaken && pass!.heard) else { return }
        let atPause = segmenter.silentSeconds >= Self.pauseSeconds
        let sincePass = SpeechSegmenter.seconds(bytesSincePass)
        if speechSincePass {
            let refresh = Self.refreshSeconds(window: SpeechSegmenter.seconds(segmenter.buffer.count))
            // Not in the first moment of quiet: a refresh then would hold up the
            // pause's own pass, which is the one that matters.
            guard atPause || (segmenter.lastChunkWasSpeech && sincePass >= refresh) else { return }
        } else {
            // A noise spoiled the pause's pass: hear it again once it is quiet,
            // at most every second.
            guard atPause, let pass, pass.stale, sincePass >= 1,
                  SpeechSegmenter.seconds(surelyQuietBytes) >= Self.pauseSeconds else { return }
        }
        let next = Pass(atPause: atPause)
        // A refresh is overtaken by definition; at the coming pause the words
        // since it still need a pass, so `speechSincePass` stays set for it.
        speechSincePass = !atPause
        bytesSincePass = 0
        next.overtaken = !atPause
        next.stale = !atPause
        pass = next
        let window = segmenter.buffer
        let known = polished
        next.task = Task { [service, pipeline, tone, weak self] in
            defer { self?.lock.withLock { next.done = true } }
            let piece = try await service.piece(
                pcm: window, pipeline: pipeline, tone: tone, known: known,
                shouldPolish: { [weak self] in self?.lock.withLock { !next.overtaken } ?? false },
                onRaw: { [weak self] text in
                    self?.show { live in
                        next.heard = true
                        if let piece = next.piece { live.pieceTexts[piece] = text }
                        else if live.pass === next { live.windowText = text }
                    }
                })
            self?.lock.withLock { if let self, self.pass === next, !next.overtaken { self.polished = piece } }
            return piece
        }
    }

    /// Updates what was heard and publishes all of it.
    private func show(_ update: (LiveTranscriber) -> Void) {
        let text = lock.withLock {
            update(self)
            return OpenAITranscriptionService.join((pieceTexts + [windowText]).filter { !$0.isEmpty })
        }
        if !text.isEmpty { partialSink.yield(text) }
    }
}
