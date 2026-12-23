import Network
import XCTest
@testable import Voxa

final class CleanupTests: XCTestCase {
    func testFillersMatchNativeCases() {
        let cases = [
            "อ่า ผมว่า เอ่อ ไปกินข้าวกันดีกว่า": "ผมว่า ไปกินข้าวกันดีกว่า",
            "อ่าาา, เราต้องอ่านเอกสาร อืมมม ก่อน": "เราต้องอ่านเอกสาร ก่อน",
            "Um, so we should, uh, ship it, ummm.": "so we should, ship it",
            "Is it ready, uh?": "Is it ready?",
            "เอ่อ": "",
            "อ่านหนังสือ เอ่อล้น Uhura humid": "อ่านหนังสือ เอ่อล้น Uhura humid",
        ]
        for (input, expected) in cases {
            XCTAssertEqual(TranscriptCleanup.clean(input, removeFillers: true), expected)
        }
        XCTAssertEqual(TranscriptCleanup.clean("อ่า ผมว่า", removeFillers: false), "อ่า ผมว่า")
    }

    func testVocabularyLimits() throws {
        XCTAssertEqual(try parseVocabulary(" GraphQL \n\nN+1\n"), ["GraphQL", "N+1"])
        XCTAssertThrowsError(try parseVocabulary("Redis\nRedis"))
        XCTAssertThrowsError(try parseVocabulary(String(repeating: "a", count: 21)))
        XCTAssertThrowsError(try parseVocabulary((0...50).map(String.init).joined(separator: "\n")))
    }

    func testEditDistance() {
        XCTAssertEqual(editDistance("ขอเลื่อนนัดไปวันสุก", "ขอเลื่อนนัดไปวันศุกร์"), 3)
        XCTAssertEqual(editDistance("my gration", "migration"), 2)
        XCTAssertEqual(editDistance("same", "same"), 0)
        XCTAssertEqual(editDistance("", "abc"), 3)
        XCTAssertEqual(editDistance("kitten", "sitting"), 3)
    }

    func testComparisonFilesAndSummary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ComparisonFiles(directory: directory)
        let entries = [("a", Provider.elevenlabs, "abcd", 1.0), ("b", .elevenlabs, "abcdef", 3.0), ("c", .gemini, "สวัสดี", 2.0)].map {
            Dictation(id: $0.0, date: 0, provider: $0.1, text: $0.2, ready: 0.5, wait: $0.3, audio: 1)
        }
        try entries.forEach(files.append)
        XCTAssertEqual(files.dictations(), entries)
        try files.save(["a": Review(transcript: "abcd", corrected: "abxd"), "b": Review(transcript: "abcdef", corrected: "abcdef")])
        let summary = ProviderSummary(.elevenlabs, dictations: files.dictations(), reviews: files.reviews())
        XCTAssertEqual(summary.accuracy!, 0.9, accuracy: 0.0001)
        XCTAssertEqual(summary.wait, 2)
        XCTAssertEqual(summary.reviewed, 2)
        XCTAssertNil(ProviderSummary(.gemini, dictations: files.dictations(), reviews: files.reviews()).accuracy)
        try files.clear()
        XCTAssertTrue(files.dictations().isEmpty && files.reviews().isEmpty)
    }

    func testKeychainRoundTrip() {
        let original = APIKeyStore.load(.gemini) ?? ""
        defer { APIKeyStore.save(original, for: .gemini) }
        XCTAssertEqual(APIKeyStore.save(" key \n", for: .gemini), errSecSuccess)
        XCTAssertEqual(APIKeyStore.load(.gemini), "key")
        APIKeyStore.save("", for: .gemini)
        XCTAssertNil(APIKeyStore.load(.gemini))
    }
}

@MainActor
final class SessionTests: XCTestCase {
    func testScribeStreamsAllAudioAndCommitsOnce() async throws {
        let server = try await MockServer { event in
            event["commit"] as? Bool == true ? [["message_type": "committed_transcript", "text": "เอ่อ สวัสดี hello."]] : []
        }
        await server.greet(["message_type": "session_started"])
        var settings = VoxaSettings()
        settings.keyterms = ["N+1"]
        let audio = Data((0..<20_000).map { UInt8($0 % 251) })
        let text = try await transcribe(settings, audio: audio, server: server).get()
        XCTAssertEqual(text, "สวัสดี hello")
        let sent = await server.received
        XCTAssertEqual(sent.reduce(Data()) { $0 + Data(base64Encoded: $1["audio_base_64"] as! String)! }, audio)
        XCTAssertEqual(sent.map { $0["commit"] as! Bool }, [false, false, true])
    }

    func testLongScribeRecordingKeepsEverySegment() async throws {
        let count = Counter()
        let server = try await MockServer { event in
            event["commit"] as? Bool == true ? [["message_type": "committed_transcript", "text": "part\(count.next())"]] : []
        }
        await server.greet(["message_type": "session_started"])
        // 100 s of tone with a one-second pause at 25 s, then no pauses.
        let audio = (0..<100).reduce(into: Data()) { data, second in
            let sample = Int16(second == 25 ? 0 : 8_000)
            for _ in 0..<16_000 { withUnsafeBytes(of: sample) { data.append(contentsOf: $0) } }
        }
        let text = try await transcribe(VoxaSettings(), audio: audio, server: server).get()
        XCTAssertEqual(text, "part1 part2 part3 part4")
        var bytes = 0
        var commits: [Double] = []
        for event in await server.received {
            bytes += Data(base64Encoded: event["audio_base_64"] as! String)!.count
            if event["commit"] as! Bool { commits.append(Double(bytes) / 32_000) }
        }
        XCTAssertEqual(commits, [25.2, 55.2, 85.2, 100])
    }

    func testFailureKeepsTextSoFar() async throws {
        let count = Counter()
        let server = try await MockServer { event in
            guard event["commit"] as? Bool == true else { return [] }
            return [count.next() == 1 ? ["message_type": "committed_transcript", "text": "first"] : ["message_type": "session_time_limit_exceeded"]]
        }
        await server.greet(["message_type": "session_started"])
        let (text, error) = await run(VoxaSettings(), audio: Data(count: 40 * 32_000), server: server)
        XCTAssertEqual(text, "first")
        XCTAssertEqual(error as? TranscriptionError, .rejected)
    }

    func testGeminiSmartKeepsLatestText() async throws {
        let text = try await gemini(removeFillers: true, segments: ["Jitta", "Jitta สวัสดี hello."]).get()
        XCTAssertEqual(text, "Jitta สวัสดี hello")
    }

    func testGeminiVerbatimJoinsSegments() async throws {
        let text = try await gemini(removeFillers: false, segments: ["สวัสดี", "hello."]).get()
        XCTAssertEqual(text, "สวัสดี hello")
    }

    func testServiceErrorFails() async throws {
        let server = try await MockServer { _ in [] }
        await server.greet(["message_type": "auth_error"])
        let result = await transcribe(VoxaSettings(), audio: Data(count: 100), server: server)
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? TranscriptionError, .rejected) }
    }

    func testRequestsKeepKeyOutOfURL() {
        var settings = VoxaSettings()
        settings.keyterms = ["N+1", "Pub/Sub"]
        for provider in Provider.allCases {
            settings.provider = provider
            let request = TranscriptionSession.request(settings: settings, apiKey: "secret")
            XCTAssertFalse(request.url!.absoluteString.contains("secret"))
            XCTAssertEqual(request.value(forHTTPHeaderField: provider == .gemini ? "x-goog-api-key" : "xi-api-key"), "secret")
        }
        settings.provider = .elevenlabs
        XCTAssertTrue(TranscriptionSession.request(settings: settings, apiKey: "k").url!.absoluteString.contains("keyterms=N%2B1"))
    }

    private func gemini(removeFillers: Bool, segments: [String]) async throws -> Result<String, Error> {
        let server = try await MockServer { event in
            if event["setup"] != nil { return [["setupComplete": [String: Any]()]] }
            guard (event["realtimeInput"] as? [String: Any])?["activityEnd"] != nil else { return [] }
            return segments.map { ["serverContent": ["inputTranscription": ["text": $0]]] } + [["serverContent": ["turnComplete": true]]]
        }
        var settings = VoxaSettings()
        settings.provider = .gemini
        settings.removeFillers = removeFillers
        return await transcribe(settings, audio: Data(count: 9_000), server: server)
    }

    private func transcribe(_ settings: VoxaSettings, audio: Data, server: MockServer) async -> Result<String, Error> {
        let (text, error) = await run(settings, audio: audio, server: server)
        return error.map { .failure($0) } ?? .success(text)
    }

    private func run(_ settings: VoxaSettings, audio: Data, server: MockServer) async -> (String, Error?) {
        let endpoint = await server.url
        var session: TranscriptionSession?
        let result: (String, Error?) = await withCheckedContinuation { continuation in
            session = TranscriptionSession(settings: settings, apiKey: "key", endpoint: endpoint) { continuation.resume(returning: ($0, $1)) }
            session!.start()
            session!.append(audio)
            session!.finish()
        }
        _ = session
        return result
    }
}

private final class Counter {
    private var value = 0
    func next() -> Int { value += 1; return value }
}

private actor MockServer {
    private let listener: NWListener
    private let respond: ([String: Any]) -> [[String: Any]]
    private var greeting: [String: Any]?
    private(set) var received: [[String: Any]] = []
    var url: URL { URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)")! }

    init(respond: @escaping ([String: Any]) -> [[String: Any]]) async throws {
        self.respond = respond
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in Task { await self?.accept(connection) } }
        await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { if case .ready = $0 { continuation.resume() } }
            listener.start(queue: .global())
        }
    }

    func greet(_ event: [String: Any]) { greeting = event }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: .global())
        if let greeting { send(greeting, on: connection) }
        read(connection)
    }

    private func read(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { return }
            Task { await self.handle(data, on: connection) }
        }
    }

    private func handle(_ data: Data, on connection: NWConnection) {
        if let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            received.append(event)
            respond(event).forEach { send($0, on: connection) }
        }
        read(connection)
    }

    private func send(_ event: [String: Any], on connection: NWConnection) {
        let context = NWConnection.ContentContext(identifier: "event", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
        connection.send(content: try! JSONSerialization.data(withJSONObject: event), contentContext: context, completion: .idempotent)
    }
}
