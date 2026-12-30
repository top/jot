import Foundation

public enum LLMThinkingControl: String, CaseIterable, Sendable {
    case none
    case chatTemplate
    case enableThinking
    case reasoningEffort
}

public struct OpenAIConfig: Sendable, Equatable {
    public var baseURL: String
    public var asrModel: String
    public var llmModel: String
    public var llmThinkingEnabled: Bool
    public var llmThinkingControl: LLMThinkingControl

    public init(baseURL: String = "", asrModel: String = "", llmModel: String = "",
                llmThinkingEnabled: Bool = false, llmThinkingControl: LLMThinkingControl = .none) {
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.asrModel = asrModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.llmModel = llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.llmThinkingEnabled = llmThinkingEnabled
        self.llmThinkingControl = llmThinkingControl
    }

    public var endpoint: URL? {
        guard let url = URL(string: baseURL),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    public var isConfigured: Bool { endpoint != nil && !asrModel.isEmpty }
}

public actor OpenAIClient {
    private let session: URLSession
    private let ownsSession: Bool
    private let apiKey: String

    public static func makeEphemeralConfiguration(timeoutForResource: TimeInterval = 300) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForResource = timeoutForResource
        // Keep HTTP/2 multiplexing, but disable HTTP/1.1 pipelining (unsupported
        // or rejected on POST by many reverse proxies and API gateways) and
        // strip cookies/cache/credential jars so API requests stay stateless.
        configuration.httpShouldUsePipelining = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return configuration
    }

    public init(apiKey: String, session: URLSession? = nil) {
        self.apiKey = apiKey
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            self.session = URLSession(configuration: Self.makeEphemeralConfiguration())
            self.ownsSession = true
        }
    }

    public func transcribe(wavData: Data, config: OpenAIConfig, vocabulary: [String], deadline: TimeInterval) async throws -> String {
        let boundary = "Jot-\(UUID().uuidString)"
        let body = Self.transcriptionBody(wavData: wavData, model: config.asrModel, vocabulary: vocabulary, boundary: boundary)
        let data = try await post(path: "audio/transcriptions", body: body,
                                  contentType: "multipart/form-data; boundary=\(boundary)",
                                  config: config, model: config.asrModel, deadline: deadline)
        return try Self.extractTranscript(from: data)
    }

    /// Streamed, so a dead server is noticed in seconds and a reply that grows
    /// past `maxLetters` (already certain to be rejected) stops right there.
    /// `maxTokens`: an output budget sized to the input, so a model that starts
    /// answering or rambling stops fast (finish_reason "length" → caller keeps
    /// raw) instead of generating for half a minute.
    public func cleanup(system: String, transcript: String, config: OpenAIConfig,
                        maxTokens: Int?, maxLetters: Int? = nil, deadline: TimeInterval,
                        firstByte: TimeInterval = TimeoutPolicy.cleanupFirstByte,
                        stall: TimeInterval = TimeoutPolicy.cleanupStall) async throws -> String {
        let body = try Self.chatBody(messages: Self.messages(system: system, user: PromptV1.wrapTranscript(transcript)),
                                     config: config, maxTokens: maxTokens, stream: true)
        let request = try postRequest(path: "chat/completions", body: body, contentType: "application/json",
                                      config: config, deadline: deadline)
        let progress = Progress()
        return try await Self.mappingURLErrors {
            try await withThrowingTaskGroup(of: String.self) { [session] group in
                group.addTask {
                    let (bytes, response) = try await session.bytes(for: request, delegate: SlowRequestLogger.shared)
                    return try await Self.readCompletion(bytes, response: response, model: config.llmModel,
                                                         maxLetters: maxLetters, progress: progress)
                }
                group.addTask {
                    let started = Date()
                    while true {
                        try await Task.sleep(nanoseconds: 100_000_000)
                        let quiet = progress.last.map { Date().timeIntervalSince($0) > stall }
                            ?? (Date().timeIntervalSince(started) > firstByte)
                        if quiet || Date().timeIntervalSince(started) > deadline { throw DeadlineExceeded() }
                    }
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        }
    }

    /// Loads the model and fills its prompt cache; the answer is thrown away.
    public func warmUp(system: String, config: OpenAIConfig) async throws {
        let body = try Self.chatBody(messages: Self.messages(system: system, user: PromptV1.wrapTranscript("")),
                                     config: config, maxTokens: 1, stream: false)
        _ = try await post(path: "chat/completions", body: body, contentType: "application/json",
                           config: config, model: config.llmModel, deadline: TimeoutPolicy.warmUp)
    }

    /// When the last line of a stream arrived.
    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date?
        var last: Date? { lock.lock(); defer { lock.unlock() }; return date }
        func tick() { lock.lock(); date = Date(); lock.unlock() }
    }

    private static func readCompletion(_ bytes: URLSession.AsyncBytes, response: URLResponse, model: String,
                                       maxLetters: Int?, progress: Progress) async throws -> String {
        guard let http = response as? HTTPURLResponse else { throw TranscriptionError.network("non-http") }
        // Errors, and servers that ignore `stream`, answer with one JSON document.
        let streamed = http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("event-stream") == true
        guard streamed, (200...299).contains(http.statusCode) else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            try checkResponse(status: http.statusCode, data: data, model: model)
            return try extractCompletion(from: data)
        }
        var text = "", letters = 0, finished = false
        for try await line in bytes.lines {
            // Not on ": keep-alive" comments: those mean waiting, not progress.
            guard line.hasPrefix("data:") else { continue }
            progress.tick()
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { finished = true; break }
            guard let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            if object["error"] != nil { throw TranscriptionError.network("stream_error") }
            guard let choice = (object["choices"] as? [[String: Any]])?.first else { continue }
            if let delta = (choice["delta"] as? [String: Any])?["content"] as? String {
                text += delta
                letters += ValidationGate.letterCount(delta)
                if let maxLetters, letters > maxLetters { throw TranscriptionError.network("overlong_completion") }
            }
            if let reason = choice["finish_reason"] as? String {
                guard reason != "length" else { throw TranscriptionError.network("truncated_completion") }
                finished = true
            }
        }
        // A connection that drops mid-answer ends the stream just as quietly as
        // a finished one; half a cleanup must never replace the whole transcript.
        guard finished else { throw TranscriptionError.network("truncated_completion") }
        return text
    }

    /// One-step mode: the audio rides inside a chat/completions request as an
    /// `input_audio` part, so one audio-capable chat model transcribes AND cleans.
    public func transcribeAndClean(wavData: Data, system: String, config: OpenAIConfig,
                                   maxTokens: Int?, deadline: TimeInterval) async throws -> String {
        try await chat(messages: Self.messages(system: system, user: Self.audioContent(wavData: wavData)),
                       config: config, maxTokens: maxTokens, deadline: deadline)
    }

    static func audioContent(wavData: Data) -> [[String: Any]] {
        [["type": "input_audio", "input_audio": ["data": wavData.base64EncodedString(), "format": "wav"]]]
    }

    static func messages(system: String, user: Any) -> [[String: Any]] {
        [["role": "system", "content": system], ["role": "user", "content": user]]
    }

    private func chat(messages: [[String: Any]], config: OpenAIConfig, maxTokens: Int?,
                      deadline: TimeInterval) async throws -> String {
        let body = try Self.chatBody(messages: messages, config: config, maxTokens: maxTokens, stream: false)
        let data = try await post(path: "chat/completions", body: body, contentType: "application/json",
                                  config: config, model: config.llmModel, deadline: deadline)
        return try Self.extractCompletion(from: data)
    }

    private static func chatBody(messages: [[String: Any]], config: OpenAIConfig, maxTokens: Int?, stream: Bool) throws -> Data {
        var payload = chatPayload(messages: messages, config: config)
        payload["stream"] = stream
        // Reasoning tokens count against max_tokens; with thinking on, a cap
        // would cut the answer off, so only bound the no-thinking case.
        if let maxTokens, !(config.llmThinkingEnabled && config.llmThinkingControl != .none) {
            payload["max_tokens"] = maxTokens
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    static func chatPayload(messages: [[String: Any]], config: OpenAIConfig) -> [String: Any] {
        var payload: [String: Any] = [
            "model": config.llmModel,
            "messages": messages,
            // Cleanup has one right answer; sampling only adds variance (the
            // same prompt flipped between Chinese and an English translation).
            "temperature": 0,
        ]
        switch config.llmThinkingControl {
        case .none:
            break
        case .chatTemplate:
            payload["chat_template_kwargs"] = ["enable_thinking": config.llmThinkingEnabled]
        case .enableThinking:
            payload["enable_thinking"] = config.llmThinkingEnabled
        case .reasoningEffort:
            payload["reasoning_effort"] = config.llmThinkingEnabled ? "medium" : "none"
        }
        return payload
    }

    public enum ConnectionCheck: Equatable, Sendable {
        case reachable
        case rejected(String)
        case unreachable
        case unverified
    }

    public func checkConnection(config: OpenAIConfig) async -> ConnectionCheck {
        guard let endpoint = config.endpoint else { return .rejected("Enter a valid Base URL.") }
        let request = request(endpoint, "models", timeout: 10)
        do {
            let (data, response) = try await Self.withDeadline(seconds: 10) { [session, request] in
                try await session.data(for: request)
            }
            guard let http = response as? HTTPURLResponse else { return .unreachable }
            switch http.statusCode {
            case 200: return .reachable
            case 400, 401, 403: return .rejected(Self.errorMessage(from: data) ?? "Connection rejected (HTTP \(http.statusCode)).")
            case 500...599: return .unreachable
            default: return .unverified
            }
        } catch { return .unreachable }
    }

    public func fetchModels(config: OpenAIConfig) async throws -> [String] {
        guard let endpoint = config.endpoint else { throw TranscriptionError.badRequest("Enter a valid Base URL.") }
        let request = request(endpoint, "models", timeout: 10)
        let (data, response) = try await Self.withDeadline(seconds: 10) { [session, request] in
            try await session.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else { throw TranscriptionError.network("non-http") }
        guard (200...299).contains(http.statusCode) else {
            let message = Self.errorMessage(from: data) ?? "HTTP \(http.statusCode)"
            throw TranscriptionError.badRequest(message)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArray = json["data"] as? [[String: Any]] else {
            throw TranscriptionError.network("invalid_models_response")
        }
        let ids = dataArray.compactMap { $0["id"] as? String }
        return ids.sorted()
    }

    /// The key is optional: local servers take none, and a remote one that wants
    /// it answers 401, which is already reported as a key problem.
    private func request(_ endpoint: URL, _ path: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: endpoint.appendingPathComponent(path), timeoutInterval: timeout)
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func postRequest(path: String, body: Data, contentType: String, config: OpenAIConfig,
                             deadline: TimeInterval) throws -> URLRequest {
        guard let endpoint = config.endpoint else { throw TranscriptionError.badRequest("Enter a valid Base URL.") }
        var request = request(endpoint, path, timeout: deadline)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    private func post(path: String, body: Data, contentType: String, config: OpenAIConfig,
                      model: String, deadline: TimeInterval) async throws -> Data {
        let request = try postRequest(path: path, body: body, contentType: contentType, config: config, deadline: deadline)
        let (data, response) = try await Self.mappingURLErrors { [session] in
            try await Self.withDeadline(seconds: deadline) {
                try await session.data(for: request, delegate: SlowRequestLogger.shared)
            }
        }
        guard let http = response as? HTTPURLResponse else { throw TranscriptionError.network("non-http") }
        try Self.checkResponse(status: http.statusCode, data: data, model: model)
        return data
    }

    private static func mappingURLErrors<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch is DeadlineExceeded {
            throw TranscriptionError.timeout
        } catch let error as URLError {
            switch error.code {
            // Ours, not the network's: no retry, and the pooled connection stays.
            case .cancelled: throw CancellationError()
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: throw TranscriptionError.offline
            case .timedOut: throw TranscriptionError.timeout
            default: throw TranscriptionError.network(error.code.rawValue.description)
            }
        }
    }

    static func checkResponse(status: Int, data: Data, model: String) throws {
        let message = errorMessage(from: data) ?? "HTTP \(status)"
        switch status {
        case 200...299: return
        case 401: throw TranscriptionError.auth
        case 403, 404: throw TranscriptionError.modelUnavailable(model: model, detail: message)
        case 429:
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let error = object?["error"] as? [String: Any]
            let code = error?["code"] as? String ?? error?["type"] as? String
            if code == "insufficient_quota" || code == "billing_hard_limit_reached" {
                throw TranscriptionError.rateLimitedDaily
            }
            throw TranscriptionError.rateLimitedTransient
        case 400, 405, 413, 415, 422: throw TranscriptionError.badRequest(message)
        default: throw TranscriptionError.network("http_\(status)")
        }
    }

    static func transcriptionBody(wavData: Data, model: String, vocabulary: [String], boundary: String) -> Data {
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        func field(_ name: String, _ value: String) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        field("model", model)
        field("response_format", "json")
        if !vocabulary.isEmpty { field("prompt", vocabulary.joined(separator: ", ")) }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
        body.append(wavData)
        append("\r\n--\(boundary)--\r\n")
        return body
    }

    static func extractTranscript(from data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String else { throw TranscriptionError.network("invalid_transcription_response") }
        return text
    }

    static func extractCompletion(from data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]], let first = choices.first,
              let message = first["message"] as? [String: Any],
              let text = message["content"] as? String else { throw TranscriptionError.network("invalid_completion_response") }
        guard first["finish_reason"] as? String != "length" else { throw TranscriptionError.network("truncated_completion") }
        return text
    }

    static func errorMessage(from data: Data) -> String? {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let errorDict = object["error"] as? [String: Any] {
                let msg = nonEmpty(errorDict["message"] as? String)
                let detail = nonEmpty(errorDict["error"] as? String)
                if let msg, let detail, detail != msg {
                    return "\(msg): \(detail)"
                }
                return msg ?? detail
            }
            return nonEmpty(object["error"] as? String)
                ?? nonEmpty(object["detail"] as? String)
                ?? nonEmpty(object["message"] as? String)
        }
        if let raw = nonEmpty(String(data: data, encoding: .utf8)) {
            return String(raw.prefix(200))
        }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    struct DeadlineExceeded: Error {}

    static func withDeadline<Value: Sendable>(seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw DeadlineExceeded()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }
}
/// Says where a slow request spent its time. Some dictations hang until the
/// deadline and then succeed on retry in a second or two; this tells a dead
/// reused connection apart from a server that received the audio and sat on it.
private final class SlowRequestLogger: NSObject, URLSessionTaskDelegate {
    static let shared = SlowRequestLogger()

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard metrics.taskInterval.duration > 5, let last = metrics.transactionMetrics.last else { return }
        Log.transcription.notice("slow request: \(metrics.taskInterval.duration, format: .fixed(precision: 1), privacy: .public)s, reused connection=\(last.isReusedConnection, privacy: .public), upload finished=\(last.requestEndDate != nil, privacy: .public), response started=\(last.responseStartDate != nil, privacy: .public)")
    }
}
