import Foundation

extension CrossSourceEchoTranscriptFilter {
    private static let minimumFuzzyWordLength = 4
    private static let minimumFuzzySimilarity = 0.62

    private static let canonicalExpansions: [String: [String]] = [
        "gonna": ["going", "to"],
        "wanna": ["want", "to"],
        "gotta": ["got", "to"],
        "kinda": ["kind", "of"],
        "sorta": ["sort", "of"],
        "'cause": ["because"],
        "cause": ["because"],
        "cuz": ["because"],
        "alright": ["all", "right"],
        "ok": ["okay"],
        "1st": ["first"],
        "2nd": ["second"],
        "3rd": ["third"],
        "i'm": ["i", "am"],
        "i'll": ["i", "will"],
        "i've": ["i", "have"],
        "i'd": ["i", "would"],
        "we're": ["we", "are"],
        "you're": ["you", "are"],
        "they're": ["they", "are"],
        "it's": ["it", "is"],
        "that's": ["that", "is"],
        "there's": ["there", "is"],
        "what's": ["what", "is"],
        "he's": ["he", "is"],
        "she's": ["she", "is"]
    ]

    static func matchesSystemTokens(
        micTokens: [NormalizedToken],
        sysTokens: [NormalizedToken],
        confirmedLag: TimeInterval?
    ) -> Bool {
        var matchedCount = 0
        for mic in micTokens {
            let windowStart: TimeInterval
            let windowEnd: TimeInterval
            if let lag = confirmedLag {
                windowStart = (mic.start - lag) - alignedMatchTolerance
                windowEnd = (mic.end - lag) + alignedMatchTolerance
            } else {
                windowStart = mic.start - fallbackMaxLag
                windowEnd = mic.start - fallbackMinLag
            }

            if hasMatchingSystemToken(
                for: mic,
                in: sysTokens,
                windowStart: windowStart,
                windowEnd: windowEnd,
                allowFuzzy: confirmedLag != nil
            ) {
                matchedCount += 1
            }
        }

        return matchedCount * 2 >= micTokens.count
    }

    static func tokenize(spans: [TimedTranscriptSpan]) -> [NormalizedToken] {
        spans.flatMap { tokenize(span: $0) }
    }

    static func tokenize(span: TimedTranscriptSpan) -> [NormalizedToken] {
        let boundaryCharacters = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
        let normalizedRaw = span.text
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "-", with: " ")
            .lowercased()
        let rawWords = normalizedRaw
            .split(whereSeparator: { $0.isWhitespace })
            .map { raw -> String in
                let rawString = String(raw)
                return rawString == "'cause"
                    ? rawString
                    : rawString.trimmingCharacters(in: boundaryCharacters)
            }
            .filter { !$0.isEmpty }

        let expandedWords = rawWords.flatMap { word -> [String] in
            if let expansion = canonicalExpansions[word] {
                return expansion
            }
            if word.hasSuffix("'s"), word.count > 2 {
                return [String(word.dropLast(2))]
            }
            return [word]
        }

        guard !expandedWords.isEmpty else {
            return []
        }

        let duration = max(0, span.end - span.start)
        let slice = duration / Double(expandedWords.count)
        return expandedWords.enumerated().map { index, word in
            NormalizedToken(
                word: word,
                start: span.start + Double(index) * slice,
                end: span.start + Double(index + 1) * slice
            )
        }
    }

    private static func hasMatchingSystemToken(
        for mic: NormalizedToken,
        in sysTokens: [NormalizedToken],
        windowStart: TimeInterval,
        windowEnd: TimeInterval,
        allowFuzzy: Bool
    ) -> Bool {
        let firstIndex = lowerBound(in: sysTokens, targetStart: windowStart - 1.0)
        for index in firstIndex..<sysTokens.count {
            let sys = sysTokens[index]
            if sys.start > windowEnd {
                break
            }
            guard sys.end >= windowStart else {
                continue
            }

            if tokensMatch(mic: mic.word, sys: sys.word, allowFuzzy: allowFuzzy) {
                return true
            }

            if allowFuzzy, index + 1 < sysTokens.count {
                let next = sysTokens[index + 1]
                if next.start <= windowEnd,
                    tokensMatch(mic: mic.word, sys: sys.word + next.word, allowFuzzy: true) {
                    return true
                }
            }
        }
        return false
    }

    private static func tokensMatch(mic: String, sys: String, allowFuzzy: Bool) -> Bool {
        if mic == sys {
            return true
        }
        guard allowFuzzy else {
            return false
        }

        if mic.allSatisfy(\.isNumber),
            sys.allSatisfy(\.isNumber),
            sys.contains(mic) || mic.contains(sys) {
            return true
        }

        let maxLength = max(mic.count, sys.count)
        guard maxLength >= minimumFuzzyWordLength else {
            return false
        }

        let distance = levenshteinDistance(mic, sys)
        let similarity = 1.0 - Double(distance) / Double(maxLength)
        return similarity >= minimumFuzzySimilarity
    }

    private static func lowerBound(
        in tokens: [NormalizedToken],
        targetStart: TimeInterval
    ) -> Int {
        var low = 0
        var high = tokens.count
        while low < high {
            let mid = (low + high) / 2
            if tokens[mid].start < targetStart {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private static func levenshteinDistance(_ lhs: String, _ rhs: String) -> Int {
        let left = Array(lhs)
        let right = Array(rhs)
        if left.isEmpty { return right.count }
        if right.isEmpty { return left.count }

        var previous = Array(0...right.count)
        var current = [Int](repeating: 0, count: right.count + 1)

        for row in 1...left.count {
            current[0] = row
            for col in 1...right.count {
                let cost = left[row - 1] == right[col - 1] ? 0 : 1
                current[col] = min(
                    previous[col] + 1,
                    current[col - 1] + 1,
                    previous[col - 1] + cost
                )
            }
            swap(&previous, &current)
        }
        return previous[right.count]
    }
}
