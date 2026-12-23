import Foundation

/// Swift counterpart of remove_fillers and format_transcript in native/config.c.
enum TranscriptCleanup {
    // Hesitation sounds only; words with meaning (เออ, อ๋อ, อ่ะ, ah) are kept.
    private static let fillers = [
        "อ่า", "อ้า", "เอ่อ", "อืม", "อื้ม", "อึม", "อึ้ม", "เอิ่ม",
        "um", "uh", "uhm", "erm", "hm",
    ].map { Array($0.unicodeScalars) }
    private static let opening = Set(",(\"'".unicodeScalars)
    private static let closing = Set(",.?!;:。、…".unicodeScalars)

    static func clean(_ text: String, removeFillers: Bool) -> String {
        var result = removeFillers ? withoutFillers(text) : text
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasSuffix(".") || result.hasSuffix("。") { result.removeLast() }
        return result
    }

    private static func withoutFillers(_ text: String) -> String {
        let source = Array(text.unicodeScalars)
        var output: [Unicode.Scalar] = []
        var i = 0
        while i < source.count {
            let start = i
            while i < source.count, source[i].properties.isWhitespace { i += 1 }
            let wordStart = i
            while i < source.count, !source[i].properties.isWhitespace { i += 1 }
            let body = source[wordStart..<i].drop { opening.contains($0) }
            let punctuation = body.reversed().prefix { closing.contains($0) }.reversed()
            let core = Array(body.dropLast(punctuation.count))
            guard isFiller(core) else {
                output += source[start..<i]
                continue
            }
            // Keep a sentence ending (uh. / um?) but drop the comma that set the filler off.
            let mark = Array(punctuation)
            if mark == ["."] || mark == ["。"] || mark.contains("?") || mark.contains("!") {
                while let last = output.last, last.properties.isWhitespace || last == "," { output.removeLast() }
                output += mark
            }
        }
        return String(String.UnicodeScalarView(output))
    }

    // Each filler character may be stretched: อ่าาา, เอ่ออ, ummm.
    private static func isFiller(_ word: [Unicode.Scalar]) -> Bool {
        let word = word.map { $0.properties.lowercaseMapping }
        return !word.isEmpty && fillers.contains { filler in
            var i = 0
            for scalar in filler {
                let start = i
                while i < word.count, word[i] == String(scalar) { i += 1 }
                if i == start { return false }
            }
            return i == word.count
        }
    }
}
