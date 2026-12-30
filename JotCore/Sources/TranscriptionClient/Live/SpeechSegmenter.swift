import Foundation

/// Cuts the live 16kHz mono Int16 stream into utterance-sized segments at the
/// speaker's natural pauses, so each one can go through an ordinary batch
/// endpoint while the user is still talking.
///
/// Pure value type: no clocks, no I/O, no threads — `append` is called from the
/// audio write queue and must stay cheap and never block.
///
/// ponytail: energy VAD (per-chunk RMS against a percentile noise floor). Good
/// enough to find sentence pauses; a neural VAD is the upgrade if cuts land
/// mid-word in noisy rooms.
public struct SpeechSegmenter: Sendable {
    public struct Config: Sendable {
        /// Judge "is there speech" by the stricter test of `bufferMayHaveSpeech`
        /// instead of `minSpeechSeconds`.
        public var keepsDoubtfulAudio = false
        /// Never cut before this much audio: tiny clips cost accuracy (and
        /// Whisper-style models guess the language from each clip alone).
        public var minSeconds: Double = 3
        /// A pause this long ends a segment.
        public var pauseSeconds: Double = 0.6
        /// Hard ceiling — stays inside a 30s Whisper window.
        public var maxSeconds: Double = 25
        /// When forced to cut, pick the quietest moment in this trailing window.
        public var forcedCutWindowSeconds: Double = 5
        /// A segment with less speech than this is noise and is never sent.
        public var minSpeechSeconds: Double = 0.3
        /// Speech must clear the room by this margin…
        public var floorMarginDB: Double = 6
        /// …and this absolute level (normal speech sits around −35…−15 dBFS).
        public var absoluteSpeechDB: Double = -60
        /// The room = 20th percentile of the most recent chunk levels (~5s at
        /// the tap's ~10Hz). Speech always has gaps, so the low tail is the room.
        public var floorWindowChunks: Int = 50
        /// …but never louder than this, so long unbroken speech can't become
        /// "the room". A room louder than this just yields fewer pause cuts.
        public var floorCeilingDB: Double = -40

        public init() {}

        /// Pieces whose text is FINAL. Long enough that an ordinary dictation is
        /// recognised whole, and a long one breaks only at a real pause after
        /// 45s — short clips come back as closed sentences mid-thought. Only
        /// certain silence is dropped: a lost word costs more than a wasted
        /// request, but models given silence recite the vocabulary hint.
        public static var finalPieces: Config {
            var config = Config()
            config.minSeconds = 45
            config.maxSeconds = 75
            config.forcedCutWindowSeconds = 15
            config.minSpeechSeconds = 0
            config.keepsDoubtfulAudio = true
            return config
        }
    }

    public static let bytesPerSecond = 32_000

    private let config: Config
    /// Audio since the last cut.
    public private(set) var buffer = Data()
    /// One entry per appended chunk of the current segment: byte offset where it
    /// ends, its level, and whether it counted as speech.
    private var chunks: [(end: Int, db: Double, speech: Bool)] = []
    /// Per chunk of `chunks`: not surely quiet.
    private var doubtful: [Bool] = []
    private var recentDB: [Double] = []
    private var silentBytes = 0
    /// How long the stream has been quiet, and whether the newest chunk was speech.
    public var silentSeconds: Double { Self.seconds(silentBytes) }
    public private(set) var lastChunkWasSpeech = false
    /// Stricter than `!lastChunkWasSpeech`: the newest chunk is as quiet as the
    /// quietest recent moment, so not even a mumbled last word is in it.
    public private(set) var lastChunkWasSurelyQuiet = true

    public init(config: Config = Config()) {
        self.config = config
    }

    /// Feeds one chunk; returns any segments it completed (speech only, in order).
    public mutating func append(_ pcm: Data) -> [Data] {
        guard !pcm.isEmpty else { return [] }
        let db = Self.dBFS(pcm)
        if recentDB.count == config.floorWindowChunks { recentDB.removeFirst() }
        recentDB.append(db)
        let sorted = recentDB.sorted()
        let floor = min(sorted[Int(Double(sorted.count - 1) * 0.2)], config.floorCeilingDB)
        let speech = db > max(floor + config.floorMarginDB, config.absoluteSpeechDB)
        lastChunkWasSpeech = speech
        lastChunkWasSurelyQuiet = db <= max(sorted[0] + config.floorMarginDB, config.absoluteSpeechDB)
        buffer.append(pcm)
        chunks.append((buffer.count, db, speech))
        doubtful.append(!lastChunkWasSurelyQuiet)
        silentBytes = speech ? 0 : silentBytes + pcm.count

        let duration = Self.seconds(buffer.count)
        if duration >= config.minSeconds,
           Self.seconds(silentBytes) >= config.pauseSeconds,
           speechSeconds(in: chunks[...]) >= config.minSpeechSeconds {
            return cut(atChunk: chunks.count - 1).map { [$0] } ?? []
        }
        if duration >= config.maxSeconds {
            // Quietest chunk in the trailing window — least likely to split a word.
            let windowStart = buffer.count - Int(config.forcedCutWindowSeconds * Double(Self.bytesPerSecond))
            let candidates = chunks.indices.filter { chunks[$0].end >= windowStart && $0 < chunks.count - 1 }
            let index = candidates.min { chunks[$0].db < chunks[$1].db } ?? chunks.count - 1
            return cut(atChunk: index).map { [$0] } ?? []
        }
        return []
    }

    /// Splits after chunk `index`; returns the head if it is worth sending.
    private mutating func cut(atChunk index: Int) -> Data? {
        let head = chunks[...index]
        let offset = head.last!.end
        let segment = buffer.prefix(offset)
        let hasSpeech = config.keepsDoubtfulAudio
            ? mayHaveSpeech(upTo: index) : speechSeconds(in: head) >= config.minSpeechSeconds
        doubtful.removeFirst(index + 1)
        buffer = Data(buffer.dropFirst(offset))
        chunks = chunks[(index + 1)...].map { ($0.end - offset, $0.db, $0.speech) }
        silentBytes = 0
        var previousEnd = 0
        for chunk in chunks {
            silentBytes = chunk.speech ? 0 : silentBytes + (chunk.end - previousEnd)
            previousEnd = chunk.end
        }
        return hasSpeech ? Data(segment) : nil
    }

    /// False only when everything since the last cut is surely silence.
    public var bufferMayHaveSpeech: Bool { mayHaveSpeech(upTo: chunks.count - 1) }

    /// Speech, or 0.2s in a row that might be. A single 0.1s blip below the
    /// speech level is the room — except at the very end, where it may be a
    /// word starting.
    private func mayHaveSpeech(upTo last: Int) -> Bool {
        guard last >= 0 else { return false }
        return (0...last).contains { chunks[$0].speech || (doubtful[$0] && ($0 == last || doubtful[$0 + 1])) }
    }

    private func speechSeconds(in slice: ArraySlice<(end: Int, db: Double, speech: Bool)>) -> Double {
        var bytes = 0
        var previousEnd = slice.startIndex > 0 ? chunks[slice.startIndex - 1].end : 0
        for chunk in slice {
            if chunk.speech { bytes += chunk.end - previousEnd }
            previousEnd = chunk.end
        }
        return Self.seconds(bytes)
    }

    static func seconds(_ bytes: Int) -> Double {
        Double(bytes) / Double(bytesPerSecond)
    }

    /// RMS level of little-endian Int16 samples, in dBFS.
    static func dBFS(_ pcm: Data) -> Double {
        let count = pcm.count / 2
        guard count > 0 else { return -120 }
        var sum: Double = 0
        pcm.withUnsafeBytes { raw in
            for i in 0..<count {
                let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))
                sum += sample * sample
            }
        }
        let rms = (sum / Double(count)).squareRoot() / 32_768
        return 20 * log10(max(rms, 1e-6))
    }
}
