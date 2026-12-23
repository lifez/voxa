import Foundation

enum Provider: String, Codable, CaseIterable, Identifiable {
    case elevenlabs, gemini
    var id: Self { self }
    var name: String {
        switch self {
        case .elevenlabs: "ElevenLabs"
        case .gemini: "Gemini"
        }
    }
    var next: Provider {
        switch self {
        case .elevenlabs: .gemini
        case .gemini: .elevenlabs
        }
    }
}

/// One recording made while comparing providers. native/session.c writes the same JSON on macOS.
struct Dictation: Codable, Identifiable, Equatable {
    var id: String
    var date: Double
    var provider: Provider
    var text: String
    /// Seconds from starting to record until the provider accepts audio.
    var ready: Double
    /// Seconds from the end of the recording to the final transcript.
    var wait: Double
    /// Seconds of audio.
    var audio: Double
}

/// What the user says was actually spoken.
struct Review: Codable, Equatable {
    let text: String
    let errors: Int

    init(transcript: String, corrected: String) {
        text = corrected
        errors = editDistance(transcript, corrected)
    }

    var length: Int { text.unicodeScalars.count }
    var accuracy: Double { max(0, 1 - Double(errors) / Double(length)) }
}

/// Characters to insert, delete or replace. Thai vowels and tone marks count separately.
func editDistance(_ a: String, _ b: String) -> Int {
    var a = Array(a.precomposedStringWithCanonicalMapping.unicodeScalars)[...]
    var b = Array(b.precomposedStringWithCanonicalMapping.unicodeScalars)[...]
    // Most of a corrected transcript is unchanged; skipping it keeps long ones fast.
    while let x = a.first, x == b.first { a.removeFirst(); b.removeFirst() }
    while let x = a.last, x == b.last { a.removeLast(); b.removeLast() }
    let target = Array(b)
    var row = Array(0...target.count)
    for (i, x) in a.enumerated() {
        var diagonal = row[0]
        row[0] = i + 1
        for (j, y) in target.enumerated() {
            let substitution = diagonal + (x == y ? 0 : 1)
            diagonal = row[j + 1]
            row[j + 1] = min(diagonal + 1, row[j] + 1, substitution)
        }
    }
    return row[target.count]
}

struct ProviderSummary: Equatable {
    var accuracy: Double?
    var wait: Double?
    var ready: Double?
    var count = 0
    var reviewed = 0

    init(_ provider: Provider, dictations: [Dictation], reviews: [String: Review]) {
        let own = dictations.filter { $0.provider == provider }
        let checked = own.compactMap { reviews[$0.id] }
        let length = checked.reduce(0) { $0 + $1.length }
        // Pooled over all characters, so a one-word dictation weighs less than a long one.
        if length > 0 { accuracy = max(0, 1 - Double(checked.reduce(0) { $0 + $1.errors }) / Double(length)) }
        wait = Self.median(own.map(\.wait))
        ready = Self.median(own.map(\.ready))
        count = own.count
        reviewed = checked.count
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }
}

/// The recorder only appends dictations and the app only writes reviews, so neither overwrites the other.
struct ComparisonFiles {
    let directory: URL
    var dictationsURL: URL { directory.appendingPathComponent("comparisons.jsonl") }
    var reviewsURL: URL { directory.appendingPathComponent("comparison-reviews.json") }

    func append(_ dictation: Dictation) throws {
        let line = try JSONEncoder().encode(dictation) + Data("\n".utf8)
        guard let handle = try? FileHandle(forWritingTo: dictationsURL) else { return try line.write(to: dictationsURL) }
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    func dictations() -> [Dictation] {
        let data = (try? Data(contentsOf: dictationsURL)) ?? Data()
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? JSONDecoder().decode(Dictation.self, from: $0) }
    }

    func reviews() -> [String: Review] {
        guard let data = try? Data(contentsOf: reviewsURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Review].self, from: data)) ?? [:]
    }

    func save(_ reviews: [String: Review]) throws {
        try JSONEncoder().encode(reviews).write(to: reviewsURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: reviewsURL.path)
    }

    func clear() throws {
        for url in [dictationsURL, reviewsURL] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
