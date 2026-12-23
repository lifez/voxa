import Foundation

enum TranscriptionError: LocalizedError {
    case noAudio, network, timeout, rejected
    var errorDescription: String? {
        switch self {
        case .noAudio: "ไม่ได้ยินเสียงจากไมค์"
        case .network: "ต่อเน็ตไม่ได้"
        case .timeout: "รอนานเกินไป ลองใหม่"
        case .rejected: "ผู้ให้บริการไม่ตอบรับ เช็ก API key"
        }
    }
}

@MainActor
final class TranscriptionSession {
    static let bytesPerSecond = 16_000 * 2
    static let recordingLimit = 570 * bytesPerSecond
    private static let frame = 6_400
    /// Scribe commits on its own after about 36 seconds. Committing earlier, at a pause, keeps
    /// one transcript per commit sent, so the last one is recognizable.
    private static let segmentMinimum = 20 * bytesPerSecond
    private static let segmentMaximum = 30 * bytesPerSecond

    private let settings: VoxaSettings
    private let request: URLRequest
    private let client: URLSession
    private var socket: URLSessionWebSocketTask?
    private var upload: Task<Void, Never>?
    /// Text can accompany an error: whatever was transcribed before the failure.
    private let completion: (String, Error?) -> Void
    private var audio = Data()
    private(set) var recordedBytes = 0
    private var ready = false
    private let started = Date()
    /// Gemini accepts audio locally immediately; its upload counts toward the wait after stop.
    private(set) var readyAfter = 0.0
    private var finishing = false
    private var committed = false
    private var pendingCommits = 0
    private var segmentBytes = 0
    private var segmentLevel = 0.0
    private var done = false
    private var transcript = ""
    private var timeout: Task<Void, Never>?

    init(settings: VoxaSettings, apiKey: String, endpoint: URL? = nil, client: URLSession = .shared, completion: @escaping (String, Error?) -> Void) {
        self.settings = settings
        self.completion = completion
        self.client = client
        request = Self.request(settings: settings, apiKey: apiKey, endpoint: endpoint)
    }

    static func request(settings: VoxaSettings, apiKey: String, endpoint: URL? = nil) -> URLRequest {
        var url: URLComponents
        let header: String
        switch settings.provider {
        case .elevenlabs:
            header = "xi-api-key"
            url = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
            var items = [
                URLQueryItem(name: "model_id", value: "scribe_v2_realtime"),
                URLQueryItem(name: "audio_format", value: "pcm_16000"),
                URLQueryItem(name: "commit_strategy", value: "manual"),
                URLQueryItem(name: "language_code", value: settings.language.rawValue),
            ]
            if let secondary = settings.secondaryLanguage {
                items.append(URLQueryItem(name: "secondary_languages", value: secondary.rawValue))
            }
            items += settings.keyterms.map { URLQueryItem(name: "keyterms", value: $0) }
            if settings.removeFillers { items.append(URLQueryItem(name: "no_verbatim", value: "true")) }
            url.queryItems = items
            // URLComponents leaves "+" alone, but servers read it as a space.
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        case .gemini:
            header = "x-goog-api-key"
            url = URLComponents(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-transcribe-1:generateContent")!
        }
        if let endpoint {
            let secure = endpoint.scheme == "https" || endpoint.scheme == "wss"
            switch settings.provider {
            case .gemini: url.scheme = secure ? "https" : "http"
            case .elevenlabs: url.scheme = secure ? "wss" : "ws"
            }
            url.host = endpoint.host
            url.port = endpoint.port
        }
        var request = URLRequest(url: url.url!)
        request.setValue(apiKey, forHTTPHeaderField: header)
        if settings.provider == .gemini {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 120
        }
        return request
    }

    func start() {
        guard !done, settings.provider == .elevenlabs else { return }
        let socket = client.webSocketTask(with: request)
        self.socket = socket
        socket.resume()
        expire(after: 10)
        Task { [weak self, socket] in
            do {
                while true {
                    let message = try await socket.receive()
                    guard let self, !self.done else { return }
                    self.receive(message)
                }
            } catch {
                self?.socketFailed(error)
            }
        }
    }

    func append(_ data: Data) {
        guard !finishing, !done else { return }
        let chunk = data.prefix(Self.recordingLimit - recordedBytes)
        recordedBytes += chunk.count
        audio.append(chunk)
        if settings.provider == .elevenlabs { pump() }
    }

    func finish() {
        guard !finishing, !done else { return }
        finishing = true
        guard recordedBytes > 0 else { return complete(.noAudio) }
        switch settings.provider {
        case .elevenlabs: pump()
        case .gemini: submitRecording()
        }
    }

    func cancel() {
        done = true
        close()
    }

    private func pump() {
        guard ready, !committed else { return }
        // Scribe commits with its last audio chunk, so one is always held back.
        while audio.count >= Self.frame * 2 {
            let chunk = audio.prefix(Self.frame)
            sendAudio(chunk, commit: endsSegment(chunk))
        }
        guard finishing else { return }
        committed = true
        sendAudio(audio, commit: true)
        expire(after: 15)
    }

    private func endsSegment(_ chunk: Data) -> Bool {
        let level = chunk.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            return samples.reduce(0.0) { $0 + abs(Double($1)) } / Double(samples.count)
        }
        segmentBytes += chunk.count
        segmentLevel += level
        let average = segmentLevel * Double(Self.frame) / Double(segmentBytes)
        let paused = segmentBytes >= Self.segmentMinimum && level < average / 3
        guard paused || segmentBytes >= Self.segmentMaximum else { return false }
        segmentBytes = 0
        segmentLevel = 0
        return true
    }

    private func sendAudio(_ chunk: Data, commit: Bool) {
        let encoded = chunk.base64EncodedString()
        if commit { pendingCommits += 1 }
        send(["message_type": "input_audio_chunk", "audio_base_64": encoded, "sample_rate": 16_000, "commit": commit])
        audio = Data(audio.dropFirst(chunk.count))
    }

    private func send(_ message: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: message)
        socket?.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.socketFailed(error) }
        }
    }

    private func receive(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let binary): data = binary
        @unknown default: return
        }
        if committed { expire(after: 15) }
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return complete(.rejected)
        }
        receiveScribe(event)
    }

    private static let scribeFailures: Set = [
        "invalid_request", "quota_exceeded", "commit_throttled", "session_time_limit_exceeded", "chunk_size_exceeded",
        "insufficient_audio_activity", "rate_limited", "queue_overflow", "resource_exhausted", "unaccepted_terms",
    ]

    private func appendSegment(_ segment: String) {
        let needsSpace = transcript.last.map { !$0.isWhitespace } ?? false && segment.first.map { !$0.isWhitespace } ?? false
        transcript += (needsSpace ? " " : "") + segment
    }

    private func receiveScribe(_ event: [String: Any]) {
        let type = event["message_type"] as? String ?? ""
        if type == "session_started" {
            becomeReady()
        } else if type == "committed_transcript", let text = event["text"] as? String {
            appendSegment(text)
            pendingCommits -= 1
            if committed, pendingCommits <= 0 { complete() }
        } else if type.contains("error") || Self.scribeFailures.contains(type) {
            complete(.rejected)
        }
    }

    private func submitRecording() {
        expire(after: request.timeoutInterval)
        upload = Task { [weak self] in
            guard let self, !self.done else { return }
            do {
                var post = self.request
                post.httpBody = try await Self.geminiBody(self.settings, pcm: self.audio)
                self.audio = Data()
                try Task.checkCancellation()
                let (data, response) = try await self.client.data(for: post)
                guard !self.done else { return }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let result = try? JSONDecoder().decode(GeminiResponse.self, from: data),
                      let candidate = result.candidates.first,
                      candidate.finishReason == nil || candidate.finishReason == "STOP",
                      let parts = candidate.content?.parts else {
                    return self.complete(.rejected)
                }
                let texts = parts.compactMap(\.text)
                guard !texts.isEmpty else { return self.complete(.rejected) }
                self.transcript = texts.joined()
                self.complete()
            } catch {
                self.complete((error as? URLError)?.code == .timedOut ? .timeout : .network)
            }
        }
    }

    private struct GeminiResponse: Decodable {
        struct Candidate: Decodable { let content: Content?; let finishReason: String? }
        struct Content: Decodable { let parts: [Part] }
        struct Part: Decodable { let text: String? }
        let candidates: [Candidate]
    }

    private nonisolated static func geminiBody(_ settings: VoxaSettings, pcm: Data) async throws -> Data {
        var config: [String: Any] = [
            "languageCodes": [settings.language, settings.secondaryLanguage].compactMap { $0?.rawValue },
        ]
        if !settings.keyterms.isEmpty { config["customVocabulary"] = settings.keyterms }
        if settings.removeFillers { config["mode"] = "SMART" }

        var header = Data("RIFF".utf8)
        func append32(_ value: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { header.append(contentsOf: $0) }
        }
        append32(pcm.count + 36)
        header.append(contentsOf: "WAVEfmt ".utf8)
        append32(16)
        header.append(contentsOf: [1, 0, 1, 0]) // PCM, mono
        append32(16_000)
        append32(32_000)
        header.append(contentsOf: [2, 0, 16, 0]) // block alignment, bits per sample
        header.append(contentsOf: "data".utf8)
        append32(pcm.count)

        // Encode in multiples of three so only the final chunk has padding. Avoid holding
        // full WAV, base64 string and JSON copies together in the keyboard extension.
        var body = Data(#"{"generationConfig":{"audioTranscriptionConfig":"#.utf8)
        body.reserveCapacity((pcm.count + 46) / 3 * 4 + 4096)
        body.append(try JSONSerialization.data(withJSONObject: config))
        body.append(contentsOf: #"},"contents":[{"parts":[{"inlineData":{"mimeType":"audio/wav","data":""#.utf8)
        header.append(pcm.prefix(1))
        body.append(header.base64EncodedData())
        let chunk = 48 * 1024
        for offset in stride(from: 1, to: pcm.count, by: chunk) {
            try Task.checkCancellation()
            body.append(pcm[offset..<min(offset + chunk, pcm.count)].base64EncodedData())
        }
        body.append(contentsOf: #""}}]}]}"#.utf8)
        return body
    }

    private func becomeReady() {
        ready = true
        readyAfter = Date().timeIntervalSince(started)
        timeout?.cancel()
        pump()
    }

    private func socketFailed(_ error: Error) {
        guard let socket else { return }
        let refused = (socket.response as? HTTPURLResponse).map { $0.statusCode != 101 } ?? false
        let closed = socket.closeCode != .invalid
        complete(refused || closed ? .rejected : .network)
    }

    private func expire(after seconds: Double) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.complete(.timeout)
        }
    }

    private func complete(_ error: TranscriptionError? = nil) {
        guard !done else { return }
        done = true
        close()
        completion(TranscriptCleanup.clean(transcript, removeFillers: settings.removeFillers), error)
    }

    private func close() {
        timeout?.cancel()
        audio = Data()
        upload?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
    }
}
