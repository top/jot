// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import XCTest
import AVFoundation
@testable import JotCore

final class MultiProviderTests: XCTestCase {
    private let defaults = UserDefaults.standard
    private let testKeys = [
        "apiProviders", "asrProviderId", "llmProviderId", "openAIConfig",
        "smartCleanupPass", "asrModel", "llmModel", "oneStepAudioChat"
    ]

    override func setUp() {
        super.setUp()
        for key in testKeys { defaults.removeObject(forKey: key) }
    }

    override func tearDown() {
        for key in testKeys { defaults.removeObject(forKey: key) }
        KeychainStore.deleteAPIKey(forProviderId: "provider-a")
        KeychainStore.deleteAPIKey(forProviderId: "provider-b")
        KeychainStore.deleteAPIKey(forProviderId: "p1")
        KeychainStore.deleteAPIKey(forProviderId: "p2")
        KeychainStore.deleteAPIKey(forProviderId: "asr-p")
        KeychainStore.deleteAPIKey(forProviderId: "llm-p")
        KeychainStore.deleteAPIKey(forProviderId: "default")
        super.tearDown()
    }

    func testKeychainPerProviderStorage() {
        KeychainStore.saveAPIKey("key-a", forProviderId: "provider-a")
        KeychainStore.saveAPIKey("key-b", forProviderId: "provider-b")

        XCTAssertEqual(KeychainStore.loadAPIKey(forProviderId: "provider-a"), "key-a")
        XCTAssertEqual(KeychainStore.loadAPIKey(forProviderId: "provider-b"), "key-b")
        XCTAssertNil(KeychainStore.loadAPIKey(forProviderId: "nonexistent"))

        KeychainStore.deleteAPIKey(forProviderId: "provider-a")
        XCTAssertNil(KeychainStore.loadAPIKey(forProviderId: "provider-a"))
        XCTAssertEqual(KeychainStore.loadAPIKey(forProviderId: "provider-b"), "key-b")
    }

    func testKeychainDefaultProviderKey() {
        KeychainStore.saveAPIKey("default-key", forProviderId: "default")
        XCTAssertEqual(KeychainStore.loadAPIKey(forProviderId: "default"), "default-key")
        KeychainStore.deleteAPIKey(forProviderId: "default")
    }

    func testAutoMigrationFromLegacyConfig() {
        defaults.set([
            "baseURL": "https://api.siliconflow.cn/v1",
            "asrModel": "FunAudioLLM/SenseVoiceSmall",
            "llmModel": "deepseek-ai/DeepSeek-V3"
        ], forKey: "openAIConfig")

        let settings = SettingsStore()
        let providers = settings.providers

        XCTAssertEqual(providers.count, 1)
        XCTAssertEqual(providers.first?.id, "default")
        XCTAssertEqual(providers.first?.name, "Default Provider")
        XCTAssertEqual(providers.first?.baseURL, "https://api.siliconflow.cn/v1")
        XCTAssertEqual(settings.asrProviderId, "default")
        XCTAssertEqual(settings.llmProviderId, "default")
    }

    func testProviderCRUD() {
        // Explicitly initialize with empty list to bypass auto-migration from host environment
        let emptyData = try! JSONEncoder().encode([APIProvider]())
        defaults.set(emptyData, forKey: "apiProviders")
        defaults.removeObject(forKey: "asrProviderId")
        defaults.removeObject(forKey: "llmProviderId")

        let settings = SettingsStore()
        let providerA = APIProvider(id: "p1", name: "Groq", baseURL: "https://api.groq.com/openai/v1", cachedModels: ["whisper-large-v3"])
        let providerB = APIProvider(id: "p2", name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", cachedModels: ["deepseek-chat"])

        settings.saveProvider(providerA)
        settings.saveProvider(providerB)

        XCTAssertEqual(settings.providers.count, 2)
        XCTAssertEqual(settings.asrProviderId, "p1")
        XCTAssertEqual(settings.llmProviderId, "p1")

        settings.setLLMProvider(id: "p2", model: "deepseek-chat")
        XCTAssertEqual(settings.llmProviderId, "p2")
        XCTAssertEqual(settings.apiConfig.llmModel, "deepseek-chat")

        settings.deleteProvider(id: "p1")
        XCTAssertEqual(settings.providers.count, 1)
        XCTAssertEqual(settings.asrProviderId, "p2")
    }

    func testMultiProviderResolutionInTranscriptionPipeline() async throws {
        let emptyData = try! JSONEncoder().encode([APIProvider]())
        defaults.set(emptyData, forKey: "apiProviders")

        let settings = SettingsStore()
        let asrProvider = APIProvider(id: "asr-p", name: "ASR Provider", baseURL: "https://api.asr.test/v1")
        let llmProvider = APIProvider(id: "llm-p", name: "LLM Provider", baseURL: "https://api.llm.test/v1")

        settings.saveProvider(asrProvider)
        settings.saveProvider(llmProvider)
        settings.setASRProvider(id: "asr-p", model: "asr-model-1")
        settings.setLLMProvider(id: "llm-p", model: "llm-model-1")
        settings.setSmartCleanupPass(true)

        var requestedHosts: [String] = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TestURLProtocol.self]
        let session = URLSession(configuration: config)

        TestURLProtocol.handler = { request in
            if let host = request.url?.host {
                requestedHosts.append(host)
            }
            if request.url?.path == "/v1/audio/transcriptions" {
                return (200, Data(#"{"text":"Hello world."}"#.utf8))
            }
            if request.url?.path == "/v1/chat/completions" {
                return (200, Data(#"{"choices":[{"message":{"content":"Hello world."}}]}"#.utf8))
            }
            return (404, Data())
        }

        let cafURL = try makeCAF()
        defer { try? FileManager.default.removeItem(at: cafURL.deletingLastPathComponent()) }
        let service = makeService(settings: settings, session: session)

        let result = try await service.transcribe(audioURL: cafURL, durationSeconds: 0.1, context: DictationContext())
        XCTAssertEqual(result.rawTranscript, "Hello world.")
        XCTAssertTrue(requestedHosts.contains("api.asr.test"))
        XCTAssertTrue(requestedHosts.contains("api.llm.test"))
    }

    // MARK: - One-step (chat/completions + input_audio)

    private func makeCAF() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
        buffer.frameLength = 1600
        buffer.int16ChannelData![0].initialize(repeating: 100, count: 1600)
        let cafURL = folder.appendingPathComponent("audio.caf")
        let writer = try CAFWriter(url: cafURL, format: format)
        try writer.write(buffer)
        writer.close()
        return cafURL
    }

    private func makeService(settings: SettingsStore, session: URLSession) -> OpenAITranscriptionService {
        OpenAITranscriptionService(settings: settings, session: session, apiKeyForProvider: { id in
            id == "asr-p" ? "asr-key" : id == "llm-p" ? "llm-key" : nil
        })
    }

    private func stubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TestURLProtocol.self]
        return URLSession(configuration: config)
    }

    /// Two providers; ASR slot gets `asrModel` (empty = not configured).
    private func configureOneStep(asrModel: String) -> SettingsStore {
        defaults.set(try! JSONEncoder().encode([APIProvider]()), forKey: "apiProviders")
        let settings = SettingsStore()
        settings.saveProvider(APIProvider(id: "asr-p", name: "ASR", baseURL: "https://api.asr.test/v1"))
        settings.saveProvider(APIProvider(id: "llm-p", name: "LLM", baseURL: "https://api.llm.test/v1"))
        settings.setASRProvider(id: "asr-p", model: asrModel)
        settings.setLLMProvider(id: "llm-p", model: "omni-model")
        settings.setOneStepAudioChat(true)
        return settings
    }

    func testOneStepSendsAudioToChatModelOnly() async throws {
        let settings = configureOneStep(asrModel: "")
        var paths: [String] = []
        TestURLProtocol.handler = { request in
            paths.append(request.url!.host! + request.url!.path)
            return (200, Data(#"{"choices":[{"message":{"content":"Meet at 3."}}]}"#.utf8))
        }
        let cafURL = try makeCAF()
        defer { try? FileManager.default.removeItem(at: cafURL.deletingLastPathComponent()) }

        let result = try await makeService(settings: settings, session: stubSession())
            .transcribe(audioURL: cafURL, durationSeconds: 0.1, context: DictationContext())
        XCTAssertEqual(paths, ["api.llm.test/v1/chat/completions"])
        XCTAssertEqual(result.cleanedTranscript, "Meet at 3.")
        XCTAssertEqual(result.rawTranscript, "Meet at 3.")
        XCTAssertEqual(result.modelID, "omni-model")
    }

    func testOneStepFallsBackToTwoStepOnServerError() async throws {
        let settings = configureOneStep(asrModel: "whisper")
        TestURLProtocol.handler = { request in
            if request.url?.host == "api.llm.test" { return (503, Data()) }
            return (200, Data(#"{"text":"From ASR."}"#.utf8))
        }
        let cafURL = try makeCAF()
        defer { try? FileManager.default.removeItem(at: cafURL.deletingLastPathComponent()) }

        let result = try await makeService(settings: settings, session: stubSession())
            .transcribe(audioURL: cafURL, durationSeconds: 0.1, context: DictationContext())
        XCTAssertEqual(result.rawTranscript, "From ASR.")
        XCTAssertEqual(result.modelID, "whisper")
    }

    func testOneStepConfigErrorIsSurfacedNotMaskedByFallback() async throws {
        let settings = configureOneStep(asrModel: "whisper")
        TestURLProtocol.handler = { request in
            if request.url?.host == "api.llm.test" {
                return (400, Data(#"{"error":{"message":"audio input not supported"}}"#.utf8))
            }
            return (200, Data(#"{"text":"From ASR."}"#.utf8))
        }
        let cafURL = try makeCAF()
        defer { try? FileManager.default.removeItem(at: cafURL.deletingLastPathComponent()) }

        do {
            _ = try await makeService(settings: settings, session: stubSession())
                .transcribe(audioURL: cafURL, durationSeconds: 0.1, context: DictationContext())
            XCTFail("expected badRequest")
        } catch let error as TranscriptionError {
            XCTAssertEqual(error, .badRequest("audio input not supported"))
        }
    }

    func testApiConfiguredFollowsPipelineMode() {
        let settings = configureOneStep(asrModel: "")
        XCTAssertTrue(settings.apiConfigured, "one-step needs only the LLM slot, and a key is optional")
        settings.setOneStepAudioChat(false)
        XCTAssertFalse(settings.apiConfigured, "two-step needs an ASR model")
    }

    func testAudioContentShapeAndAnswerGuard() {
        let parts = OpenAIClient.audioContent(wavData: Data([1, 2, 3]))
        let audio = parts[0]["input_audio"] as? [String: String]
        XCTAssertEqual(audio?["data"], "AQID")
        XCTAssertEqual(audio?["format"], "wav")
        let system = PromptV1.cleanupPrompt(audio: true, tone: .neutral)
        XCTAssertTrue(system.hasPrefix(PromptV1.audioPreamble))
        XCTAssertFalse(system.contains("<transcript>"), "the audio is the user turn; no tags to mention")

        XCTAssertTrue(OpenAITranscriptionService.plausibleLength("Meet at 3.", durationSeconds: 1))
        XCTAssertFalse(OpenAITranscriptionService.plausibleLength(String(repeating: "x", count: 500), durationSeconds: 2))
    }

    // MARK: - Live recognition

    private var speech: (Double) -> [Data] { { SpeechSegmenterTests.chunks(seconds: $0, amplitude: 8_000) } }
    private var quiet: (Double) -> [Data] { { SpeechSegmenterTests.chunks(seconds: $0, amplitude: 0) } }

    /// ASR answers with the length of the audio it was sent; the LLM adds "!".
    private func stubLengths() -> (settings: SettingsStore, calls: Calls) {
        let settings = configureOneStep(asrModel: "whisper")
        settings.setOneStepAudioChat(false)
        settings.setSmartCleanupPass(true)
        let calls = Calls()
        TestURLProtocol.handler = { request in
            let body = Self.body(request)
            if request.url?.path == "/v1/audio/transcriptions" {
                let seconds = String(format: "heard%.0f", Double(body.count) / 32_000)
                calls.add("asr " + seconds)
                return (200, Data(#"{"text":"\#(seconds)"}"#.utf8))
            }
            let messages = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["messages"] as? [[String: Any]]
            let raw = (messages?.last?["content"] as? String ?? "").components(separatedBy: "\n").dropFirst().first ?? ""
            calls.add("llm " + raw)
            return (200, Data(#"{"choices":[{"message":{"content":"\#(raw)!"}}]}"#.utf8))
        }
        return (settings, calls)
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ call: String) { lock.withLock { list.append(call) } }
        var all: [String] { lock.withLock { list } }
        func wait(for call: String) async {
            for _ in 0..<500 where !all.contains(call) { try? await Task.sleep(nanoseconds: 5_000_000) }
        }
    }

    private static func body(_ request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    private func makeLive(_ settings: SettingsStore) -> LiveTranscriber {
        LiveTranscriber.make(service: makeService(settings: settings, session: stubSession()), context: DictationContext())!
    }

    private func feed(_ live: LiveTranscriber, _ chunks: [Data]) -> Int64 {
        chunks.forEach { live.enqueue($0) }
        return Int64(chunks.reduce(0) { $0 + $1.count } / 2)
    }

    func testPauseResultIsReadyAtKeyUp() async throws {
        let (settings, calls) = stubLengths()
        let live = makeLive(settings)
        let frames = feed(live, speech(2.5) + quiet(0.5))
        await calls.wait(for: "llm heard3")
        let before = calls.all
        let result = try await live.finish(frames: frames)
        XCTAssertEqual(result?.rawTranscript, "heard3")
        XCTAssertEqual(result?.cleanedTranscript, "heard3!")
        XCTAssertEqual(calls.all, before, "key-up sends nothing: the pause already did the work")
        await live.abort()
    }

    /// A real room is not steady: one louder moment in the pause must not cost
    /// the head start for good.
    func testRoomNoiseInThePauseIsHeardAgain() async throws {
        let (settings, calls) = stubLengths()
        let live = makeLive(settings)
        func room(_ amplitudes: [Double]) -> [Data] { amplitudes.flatMap { SpeechSegmenterTests.chunks(seconds: 0.1, amplitude: $0) } }
        var frames = feed(live, speech(2.5) + room([40, 75, 75, 75, 75]))
        await calls.wait(for: "llm heard3")
        frames += feed(live, room([120, 120] + Array(repeating: 75, count: 8)))
        await calls.wait(for: "llm heard4")
        let before = calls.all
        XCTAssertTrue(live.isPaused)
        let result = try await live.finish(frames: frames)
        XCTAssertEqual(result?.cleanedTranscript, "heard4!")
        XCTAssertEqual(calls.all, before)
        await live.abort()
    }

    /// Same words after a doubtful noise: heard again, but not polished again.
    func testSameWordsKeepTheirPolish() async throws {
        let (settings, calls) = stubLengths()
        let live = makeLive(settings)
        func room(_ amplitudes: [Double]) -> [Data] { amplitudes.flatMap { SpeechSegmenterTests.chunks(seconds: 0.1, amplitude: $0) } }
        var frames = feed(live, speech(2.5) + room([40, 75, 75, 75, 75]))
        await calls.wait(for: "llm heard3")
        try await Task.sleep(nanoseconds: 50_000_000) // let the pass finish
        frames += feed(live, room([75, 120])) // 3.2s: still "heard3"
        let result = try await live.finish(frames: frames)
        XCTAssertEqual(result?.cleanedTranscript, "heard3!")
        XCTAssertEqual(calls.all.filter { $0 == "asr heard3" }.count, 2, "the doubtful sound was listened to")
        XCTAssertEqual(calls.all.filter { $0 == "llm heard3" }.count, 1)
        await live.abort()
    }

    func testSpeechAfterThePauseIsNeverLost() async throws {
        let (settings, calls) = stubLengths()
        let live = makeLive(settings)
        var frames = feed(live, speech(2.5) + quiet(0.5))
        await calls.wait(for: "llm heard3")
        // A last word far quieter than the rest still counts as speech.
        frames += feed(live, SpeechSegmenterTests.chunks(seconds: 1, amplitude: 100))
        let result = try await live.finish(frames: frames)
        XCTAssertEqual(result?.rawTranscript, "heard4", "the whole window again, not just the new second")
        await live.abort()
    }

    func testBubbleShowsTheWholeWindow() async {
        let (settings, _) = stubLengths()
        let live = makeLive(settings)
        _ = feed(live, speech(2.5) + quiet(0.5))
        var iterator = live.partials.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, "heard3")
        _ = feed(live, speech(2.5) + quiet(0.5))
        let second = await iterator.next()
        XCTAssertEqual(second, "heard6", "recognised whole again, not as a second clip")
        await live.abort()
    }

    func testMissingAudioFallsBackToTheRecording() async throws {
        let (settings, _) = stubLengths()
        let live = makeLive(settings)
        let frames = feed(live, speech(2.5) + quiet(0.5))
        let result = try await live.finish(frames: frames + 1_600)
        XCTAssertNil(result)
        await live.abort()
    }

    /// 100s, live and from disk: same cut, both parts in order, nothing dropped.
    func testLongRecordingsAreCutAtAPause() async throws {
        let (settings, calls) = stubLengths()
        let audio = speech(50) + quiet(1) + speech(49)
        let live = makeLive(settings)
        let frames = feed(live, audio)
        let result = try await live.finish(frames: frames)
        XCTAssertEqual(result?.rawTranscript, "heard51 heard49")
        XCTAssertEqual(result?.cleanedTranscript, "heard51! heard49!")
        await live.abort()

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let url = folder.appendingPathComponent("audio.caf")
        let writer = try CAFWriter(url: url, format: format)
        for chunk in audio {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
            buffer.frameLength = 1_600
            chunk.withUnsafeBytes { memcpy(buffer.int16ChannelData![0], $0.baseAddress!, chunk.count) }
            try writer.write(buffer)
        }
        writer.close()
        let batch = try await makeService(settings: settings, session: stubSession())
            .transcribe(audioURL: url, durationSeconds: 100, context: DictationContext())
        XCTAssertEqual(batch.rawTranscript, "heard51 heard49")
        XCTAssertFalse(calls.all.isEmpty)
    }

    /// Field bug: the 1.6s of silence after the last piece came back as the
    /// user's dictionary, and landed in the text.
    func testSilentTailIsNotRecognised() async throws {
        let (settings, calls) = stubLengths()
        let live = makeLive(settings)
        var frames = feed(live, speech(46))
        try await Task.sleep(nanoseconds: 200_000_000) // real audio trickles in; let the refresh answer
        frames += feed(live, quiet(0.4))
        await calls.wait(for: "llm heard46")
        frames += feed(live, quiet(1.6))
        let result = try await live.finish(frames: frames)
        XCTAssertEqual(result?.cleanedTranscript, "heard46!")
        XCTAssertEqual(calls.all.filter { $0 == "asr heard46" }.count, 1, "the pause's pass became the piece")
        XCTAssertFalse(calls.all.contains { $0.hasPrefix("asr heard1") || $0.hasPrefix("asr heard2") })
        await live.abort()
    }

    func testVocabularyEcho() {
        let terms = ["词条", "Alpha", "Bravo", "Charlie", "Delta Two OS"]
        let echo = { OpenAITranscriptionService.isVocabularyEcho($0, of: terms) }
        XCTAssertTrue(echo("词条, Alpha, Bravo, Charlie, Delta Two OS."))
        XCTAssertTrue(echo("Alpha，Bravo，charlie"))
        XCTAssertFalse(echo("Alpha, Bravo"), "two terms can be a real answer")
        XCTAssertFalse(echo("Bravo, Alpha, Charlie"))
        XCTAssertFalse(echo("我们用 Alpha, Bravo, Charlie"))
    }

    func testJoiningPieces() {
        XCTAssertEqual(OpenAITranscriptionService.join(["你好。", "世界", "ok", "then"]), "你好。世界ok then")
    }

    func testWarmUpOnlyWhenThePolishIsCold() async {
        let (settings, calls) = stubLengths()
        let service = makeService(settings: settings, session: stubSession())
        service.warmUp(context: DictationContext())
        service.warmUp(context: DictationContext())
        await calls.wait(for: "llm ")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(calls.all, ["llm "])
    }
}

private final class TestURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
