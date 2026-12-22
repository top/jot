import XCTest
@testable import JotCore

final class SpeechSegmenterTests: XCTestCase {
    /// 0.1s chunks of a 220Hz tone (amplitude 0 = digital silence).
    static func chunks(seconds: Double, amplitude: Double) -> [Data] {
        (0..<Int(seconds * 10)).map { chunk in
            var data = Data(capacity: 3_200)
            for i in 0..<1_600 {
                let t = Double(chunk * 1_600 + i) / 16_000
                let sample = Int16(amplitude * sin(2 * .pi * 220 * t))
                withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
            }
            return data
        }
    }

    private func feed(_ segmenter: inout SpeechSegmenter, _ parts: [[Data]]) -> [Data] {
        parts.flatMap { $0 }.flatMap { segmenter.append($0) }
    }

    func testCutsAtPauseAndFlushesTail() {
        var segmenter = SpeechSegmenter()
        let cut = feed(&segmenter, [Self.chunks(seconds: 4, amplitude: 8_000),
                                    Self.chunks(seconds: 1, amplitude: 0),
                                    Self.chunks(seconds: 2, amplitude: 8_000)])
        XCTAssertEqual(cut.count, 1)
        XCTAssertEqual(SpeechSegmenter.seconds(cut[0].count), 4.6, accuracy: 0.05, "cut once the pause reached 0.6s")
        let tail = segmenter.flush()
        XCTAssertEqual(SpeechSegmenter.seconds(tail?.count ?? 0), 2.4, accuracy: 0.05)
        XCTAssertEqual(segmenter.totalBytes, Int64(7 * 32_000))
    }

    func testShortPauseBeforeMinimumDoesNotCut() {
        var segmenter = SpeechSegmenter()
        let cut = feed(&segmenter, [Self.chunks(seconds: 1, amplitude: 8_000),
                                    Self.chunks(seconds: 1, amplitude: 0),
                                    Self.chunks(seconds: 1, amplitude: 8_000)])
        XCTAssertTrue(cut.isEmpty, "a 2s-old segment is too short to cut")
        XCTAssertEqual(SpeechSegmenter.seconds(segmenter.flush()?.count ?? 0), 3, accuracy: 0.05)
    }

    func testSilenceIsNeverSent() {
        var segmenter = SpeechSegmenter()
        XCTAssertTrue(feed(&segmenter, [Self.chunks(seconds: 30, amplitude: 0)]).isEmpty)
        XCTAssertNil(segmenter.flush())
        XCTAssertEqual(segmenter.totalBytes, Int64(30 * 32_000))
    }

    func testContinuousSpeechIsForcedUnderCeilingWithoutLosingAudio() {
        var segmenter = SpeechSegmenter()
        // Speech with a slightly quieter stretch where the forced cut should land.
        let cut = feed(&segmenter, [Self.chunks(seconds: 22, amplitude: 8_000),
                                    Self.chunks(seconds: 0.3, amplitude: 2_000),
                                    Self.chunks(seconds: 10, amplitude: 8_000)])
        XCTAssertEqual(cut.count, 1)
        XCTAssertLessThanOrEqual(SpeechSegmenter.seconds(cut[0].count), 25)
        XCTAssertGreaterThanOrEqual(SpeechSegmenter.seconds(cut[0].count), 20)
        guard let tail = segmenter.flush() else { return XCTFail("tail lost") }
        XCTAssertEqual(cut[0].count + tail.count, 32 * 32_000 + 3 * 3_200, "nothing dropped at a forced cut")
    }

    func testSteadyRoomNoiseIsNotSpeech() {
        var segmenter = SpeechSegmenter()
        // ~-45 dBFS hum then speech, a pause in the hum, more speech.
        let cut = feed(&segmenter, [Self.chunks(seconds: 2, amplitude: 250),
                                    Self.chunks(seconds: 3, amplitude: 8_000),
                                    Self.chunks(seconds: 1, amplitude: 250),
                                    Self.chunks(seconds: 2, amplitude: 8_000)])
        XCTAssertEqual(cut.count, 1, "the hum between sentences counts as a pause")
    }

    func testJoinRules() {
        XCTAssertEqual(SegmentedLiveTranscriber.join(["今天天气不错", "我们去公园"]), "今天天气不错，我们去公园")
        XCTAssertEqual(SegmentedLiveTranscriber.join(["你好。", "再见"]), "你好。再见")
        XCTAssertEqual(SegmentedLiveTranscriber.join(["Hello there.", "How are you?"]), "Hello there. How are you?")
        XCTAssertEqual(SegmentedLiveTranscriber.join(["打开 Xcode", "then build"]), "打开 Xcode then build")
    }

    func testWAVHeader() {
        let wav = WAVEncoder.wav(pcm16kMono: Data(count: 3_200))
        XCTAssertEqual(wav.count, 44 + 3_200)
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<16], as: UTF8.self), "WAVEfmt ")
    }

    func testDiffMarksChineseFillersAsCut() {
        let segments = TranscriptDiff.segments(verbatim: "嗯那个我们明天开会", cleaned: "我们明天开会。")
        XCTAssertEqual(segments, [.init(text: "嗯那个", isCut: true), .init(text: "我们明天开会", isCut: false)])
    }
}

extension SpeechSegmenterTests {
    /// A quiet mic: speech ~-45 dBFS over a -53 dBFS room (8 dB apart, measured
    /// on a real MacBook recording). Nothing may be dropped as "silence".
    func testQuietMicKeepsEverySpokenSecond() {
        var segmenter = SpeechSegmenter()
        var sent = 0
        let room = Self.chunks(seconds: 1, amplitude: 104)    // ≈ -53 dBFS (sine RMS = A/√2)
        let voice = Self.chunks(seconds: 4, amplitude: 261)   // ≈ -45 dBFS
        for chunk in room + voice + room + voice {
            sent += segmenter.append(chunk).reduce(0) { $0 + $1.count }
        }
        sent += segmenter.flush()?.count ?? 0
        XCTAssertGreaterThanOrEqual(sent, 8 * SpeechSegmenter.bytesPerSecond)
    }
}
