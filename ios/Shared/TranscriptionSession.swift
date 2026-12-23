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

/// Streams one recording and reports its final transcript. Protocol matches native/session.c.
@MainActor
final class TranscriptionSession {
    static let bytesPerSecond = 16_000 * 2
    private static let frame = 6_400
    /// Scribe commits on its own after about 36 seconds. Committing earlier, at a pause, keeps
    /// one transcript per commit sent, so the last one is recognizable.
    private static let segmentMinimum = 20 * bytesPerSecond
    private static let segmentMaximum = 30 * bytesPerSecond

    private let settings: VoxaSettings
    private let socket: URLSessionWebSocketTask
    /// Text can accompany an error: whatever was transcribed before the failure.
    private let completion: (String, Error?) -> Void
    private var audio = Data()
    private var receivedAudio = false
    private var ready = false
    private let started = Date()
    /// Seconds from creation until the provider accepted audio.
    private(set) var readyAfter = 0.0
    private var finishing = false
    private var committed = false
    private var pendingCommits = 0
    private var segmentBytes = 0
    private var segmentLevel = 0.0
    private var done = false
    private var transcript = ""
    private var timeout: Task<Void, Never>?

    init(settings: VoxaSettings, apiKey: String, endpoint: URL? = nil, completion: @escaping (String, Error?) -> Void) {
        self.settings = settings
        self.completion = completion
        socket = URLSession.shared.webSocketTask(with: Self.request(settings: settings, apiKey: apiKey, endpoint: endpoint))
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
            url = URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
        }
        if let endpoint {
            url.scheme = endpoint.scheme
            url.host = endpoint.host
            url.port = endpoint.port
        }
        var request = URLRequest(url: url.url!)
        request.setValue(apiKey, forHTTPHeaderField: header)
        return request
    }

    static func geminiSetup(_ settings: VoxaSettings) -> [String: Any] {
        var transcription: [String: Any] = [
            "languageCodes": [settings.language, settings.secondaryLanguage].compactMap { $0?.rawValue },
        ]
        if !settings.keyterms.isEmpty { transcription["customVocabulary"] = settings.keyterms }
        if settings.removeFillers { transcription["mode"] = "SMART" }
        return ["setup": [
            "model": "models/gemini-transcribe-live-1",
            "generationConfig": ["responseModalities": ["TEXT"]],
            "realtimeInputConfig": ["automaticActivityDetection": ["disabled": true]],
            "inputAudioTranscription": transcription,
        ] as [String: Any]]
    }

    func start() {
        socket.resume()
        expire(after: 10)
        if settings.provider == .gemini { send(Self.geminiSetup(settings)) }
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
        receivedAudio = receivedAudio || !data.isEmpty
        audio.append(data)
        pump()
    }

    func finish() {
        guard !finishing, !done else { return }
        finishing = true
        guard receivedAudio else { return complete(.noAudio) }
        pump()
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
            sendAudio(chunk, commit: settings.provider == .elevenlabs && endsSegment(chunk))
        }
        guard finishing else { return }
        committed = true
        sendAudio(audio, commit: true)
        if settings.provider == .gemini { send(["realtimeInput": ["activityEnd": [String: Any]()]]) }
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
        switch settings.provider {
        case .elevenlabs:
            send(["message_type": "input_audio_chunk", "audio_base_64": encoded, "sample_rate": 16_000, "commit": commit])
        case .gemini:
            send(["realtimeInput": ["audio": ["data": encoded, "mimeType": "audio/pcm;rate=16000"]]])
        }
        audio = Data(audio.dropFirst(chunk.count))
    }

    private func send(_ message: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: message)
        socket.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.socketFailed(error) }
        }
    }

    private func receive(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let binary): data = binary // Gemini delivers its JSON in binary frames.
        @unknown default: return
        }
        if committed { expire(after: 15) }
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return complete(.rejected)
        }
        switch settings.provider {
        case .elevenlabs: receiveScribe(event)
        case .gemini: receiveGemini(event)
        }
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

    private func receiveGemini(_ event: [String: Any]) {
        if event["setupComplete"] != nil {
            send(["realtimeInput": ["activityStart": [String: Any]()]])
            return becomeReady()
        }
        if event["goAway"] != nil { return complete(.rejected) }
        guard let content = event["serverContent"] as? [String: Any] else { return }
        if let transcription = content["inputTranscription"] as? [String: Any] {
            let segment = transcription["text"] as? String ?? ""
            // SMART resends the whole edited text every time; VERBATIM sends each finalized segment.
            if settings.removeFillers {
                transcript = segment
            } else {
                appendSegment(segment)
            }
        }
        let turnEnded = content["turnComplete"] as? Bool == true || content["generationComplete"] as? Bool == true
        if turnEnded, committed { complete() }
    }

    private func becomeReady() {
        ready = true
        readyAfter = Date().timeIntervalSince(started)
        timeout?.cancel()
        pump()
    }

    private func socketFailed(_ error: Error) {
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
        socket.cancel(with: .normalClosure, reason: nil)
    }
}
