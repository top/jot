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
        KeychainStore.saveAPIKey("k", forProviderId: "asr-p")
        KeychainStore.saveAPIKey("k", forProviderId: "llm-p")
        XCTAssertTrue(settings.apiConfigured, "one-step needs only the LLM slot")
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

    // MARK: - Live (segmented)

    private func runLive(_ settings: SettingsStore, recordedBytesOffset: Int = 0) async -> (TranscriptionResult?, String?) {
        let service = makeService(settings: settings, session: stubSession())
        let live = SegmentedLiveTranscriber.make(service: service, context: DictationContext())!
        var bytes = 0
        for part in [SpeechSegmenterTests.chunks(seconds: 4, amplitude: 8_000),
                     SpeechSegmenterTests.chunks(seconds: 1, amplitude: 0),
                     SpeechSegmenterTests.chunks(seconds: 2, amplitude: 8_000)] {
            for chunk in part { live.enqueue(chunk); bytes += chunk.count }
        }
        let result = await live.finish(deadline: 6, framesWritten: Int64((bytes + recordedBytesOffset) / 2))
        var lastPartial: String?
        for await partial in live.partials { lastPartial = partial }
        return (result, lastPartial)
    }

    func testLiveTwoStepPolishesJoinedSegmentsOnce() async {
        let settings = configureOneStep(asrModel: "whisper")
        settings.setOneStepAudioChat(false)
        settings.setSmartCleanupPass(true)
        var asrCalls = 0, llmCalls = 0
        TestURLProtocol.handler = { request in
            if request.url?.path == "/v1/audio/transcriptions" {
                asrCalls += 1
                return (200, Data((asrCalls == 1 ? #"{"text":"um so the meeting is at two"}"# : #"{"text":"on thursday"}"#).utf8))
            }
            llmCalls += 1
            return (200, Data(#"{"choices":[{"message":{"content":"The meeting is at 2 on Thursday."}}]}"#.utf8))
        }
        let (result, partial) = await runLive(settings)
        XCTAssertEqual(asrCalls, 2)
        XCTAssertEqual(llmCalls, 1, "one polish over the whole text, not per segment")
        XCTAssertEqual(result?.rawTranscript, "um so the meeting is at two on thursday")
        XCTAssertEqual(result?.cleanedTranscript, "The meeting is at 2 on Thursday.")
        XCTAssertEqual(result?.modelID, "whisper+omni-model")
        XCTAssertEqual(partial, "um so the meeting is at two on thursday")
    }

    func testLiveOneStepJoinsPolishedSegments() async {
        let settings = configureOneStep(asrModel: "")
        var calls = 0
        TestURLProtocol.handler = { request in
            calls += 1
            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            return (200, Data((calls == 1 ? #"{"choices":[{"message":{"content":"今天开会。"}}]}"# : #"{"choices":[{"message":{"content":"下午三点"}}]}"#).utf8))
        }
        let (result, _) = await runLive(settings)
        XCTAssertEqual(result?.cleanedTranscript, "今天开会。下午三点")
        XCTAssertEqual(result?.rawTranscript, result?.cleanedTranscript)
    }

    func testLiveSegmentFailureFallsBackToBatch() async {
        let settings = configureOneStep(asrModel: "whisper")
        settings.setOneStepAudioChat(false)
        var asrCalls = 0
        TestURLProtocol.handler = { _ in
            asrCalls += 1
            return asrCalls == 1 ? (200, Data(#"{"text":"first"}"#.utf8)) : (400, Data(#"{"error":{"message":"bad"}}"#.utf8))
        }
        let (result, _) = await runLive(settings)
        XCTAssertNil(result, "nil hands the full recording to the batch path")
    }

    func testLiveRefusesIncompleteStream() async {
        let settings = configureOneStep(asrModel: "whisper")
        settings.setOneStepAudioChat(false)
        TestURLProtocol.handler = { _ in (200, Data(#"{"text":"words"}"#.utf8)) }
        let (result, _) = await runLive(settings, recordedBytesOffset: 3_200)
        XCTAssertNil(result, "disk holds audio the stream never saw")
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
