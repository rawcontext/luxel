import Foundation
import Testing

@testable import LuxelCore

@Suite("Cross-source echo transcript filter")
struct CrossSourceEchoTranscriptFilterTests {
    @Test("removes echoed microphone words when acoustic lag exceeds word duration with zero overlap")
    func removesEchoWithLargePositiveLag() throws {
        // 300 ms speaker-to-mic lag: short words like "I", "do", "think" do not
        // overlap their system-audio counterparts at all.
        let system = try makeSentenceSpans(
            words: ["I", "do", "think", "those", "are", "easy", "wins."],
            start: 3.0,
            wordDuration: 0.18,
            source: .system,
            prefix: "sys"
        )
        let micEcho = try makeSentenceSpans(
            words: ["I", "do", "think", "those", "are", "easy", "wins"],
            start: 3.30,
            wordDuration: 0.18,
            source: .microphone,
            prefix: "mic-echo"
        )
        let micReply = try makeSentenceSpans(
            words: ["Sounds", "good", "to", "me."],
            start: 5.5,
            wordDuration: 0.25,
            source: .microphone,
            prefix: "mic-real"
        )

        let combined = sorted(system + micEcho + micReply)
        let filtered = CrossSourceEchoTranscriptFilter.removingEcho(from: combined)

        #expect(filtered.filter { $0.source == .system }.count == system.count)
        #expect(filtered.filter { $0.source == .microphone }.map(\.text) == ["Sounds", "good", "to", "me."])
    }

    @Test("removes echoed microphone words when legacy M4A microphone track is shifted early")
    func removesEchoWithNegativeTrackOffsetAndAsrDifferences() throws {
        let system = try makeLegacyOffsetSystemSpans()
        let micEcho = try makeLegacyOffsetMicEchoSpans()
        let genuineLocalTurn: [TimedTranscriptSpan] = try [
            span("local0", "Okay,", 17.5, 17.9, .microphone),
            span("local1", "yeah.", 17.9, 18.2, .microphone),
            span("local2", "I'll", 18.2, 18.4, .microphone),
            span("local3", "do", 18.4, 18.6, .microphone),
            span("local4", "that.", 18.6, 19.0, .microphone)
        ]

        let combined = sorted(system + micEcho + genuineLocalTurn)
        let filtered = CrossSourceEchoTranscriptFilter.removingEcho(from: combined)

        #expect(filtered.filter { $0.source == .system }.map(\.id) == system.map(\.id))
        #expect(
            filtered.filter { $0.source == .microphone }.map(\.text)
                == ["Okay,", "yeah.", "I'll", "do", "that."]
        )
    }

    private func makeLegacyOffsetSystemSpans() throws -> [TimedTranscriptSpan] {
        try [
            span("s0", "I'm", 10.0, 10.2, .system),
            span("s1", "going", 10.2, 10.4, .system),
            span("s2", "to", 10.4, 10.55, .system),
            span("s3", "be", 10.55, 10.7, .system),
            span("s4", "working", 10.7, 11.0, .system),
            span("s5", "on", 11.0, 11.15, .system),
            span("s6", "hotspot", 11.15, 11.55, .system),
            span("s7", "full-time", 11.55, 11.95, .system),
            span("s8", "6317", 11.95, 12.6, .system),
            span("s9", "in", 12.6, 12.75, .system),
            span("s10", "the", 12.75, 12.9, .system),
            span("s11", "admin", 12.9, 13.25, .system),
            span("s12", "because", 13.25, 13.6, .system),
            span("s13", "Alka", 13.6, 13.9, .system),
            span("s14", "is", 13.9, 14.05, .system),
            span("s15", "out", 14.05, 14.3, .system),
            span("s16", "1st", 14.3, 14.6, .system),
            span("s17", "tomorrow.", 14.6, 15.0, .system)
        ]
    }

    private func makeLegacyOffsetMicEchoSpans() throws -> [TimedTranscriptSpan] {
        try [
            span("m0", "I'm", 9.7, 9.9, .microphone),
            span("m1", "gonna", 9.9, 10.25, .microphone),
            span("m2", "be", 10.25, 10.4, .microphone),
            span("m3", "working", 10.4, 10.7, .microphone),
            span("m4", "on", 10.7, 10.85, .microphone),
            span("m5", "housebot", 10.85, 11.25, .microphone),
            span("m6", "full", 11.25, 11.45, .microphone),
            span("m7", "time", 11.45, 11.65, .microphone),
            span("m8", "6,", 11.65, 11.8, .microphone),
            span("m9", "3, 1, 7,", 11.8, 12.3, .microphone),
            span("m10", "in", 12.3, 12.45, .microphone),
            span("m11", "Evan", 12.55, 12.9, .microphone),
            span("m12", "'cause", 12.95, 13.3, .microphone),
            span("m13", "Alka's", 13.3, 13.7, .microphone),
            span("m14", "out", 13.75, 14.0, .microphone),
            span("m15", "first,", 14.0, 14.3, .microphone),
            span("m16", "tomorrow.", 14.3, 14.7, .microphone)
        ]
    }

    @Test("preserves genuine local responses that repeat a remote speaker's word later")
    func preservesDelayedGenuineRepeat() throws {
        let system = try makeSentenceSpans(
            words: ["We", "can", "automate", "in", "the", "future.", "Okay."],
            start: 1.0,
            wordDuration: 0.25,
            source: .system,
            prefix: "sys"
        )
        let micEcho = try makeSentenceSpans(
            words: ["We", "can", "automate", "in", "the", "future."],
            start: 1.15,
            wordDuration: 0.25,
            source: .microphone,
            prefix: "mic-echo"
        )
        // Local user genuinely responds "Okay." 1.2 seconds after system's "Okay."
        let micResponse = try [
            span("mic-okay", "Okay.", 3.7, 4.0, .microphone)
        ]

        let filtered = CrossSourceEchoTranscriptFilter.removingEcho(
            from: sorted(system + micEcho + micResponse)
        )
        #expect(filtered.filter { $0.source == .microphone }.map(\.text) == ["Okay."])
    }

    @Test("does not remove unrelated microphone speech in clean headphone recordings")
    func preservesCleanHeadphoneConversation() throws {
        let system = try makeSentenceSpans(
            words: ["How", "is", "the", "release", "looking", "today?"],
            start: 0.0,
            wordDuration: 0.3,
            source: .system,
            prefix: "sys"
        )
        let mic = try makeSentenceSpans(
            words: ["Everything", "is", "merged", "and", "ready", "for", "QA."],
            start: 2.2,
            wordDuration: 0.3,
            source: .microphone,
            prefix: "mic"
        )

        let combined = sorted(system + mic)
        let filtered = CrossSourceEchoTranscriptFilter.removingEcho(from: combined)
        #expect(filtered.map(\.id) == combined.map(\.id))
    }

    // MARK: - Helpers

    private func span(
        _ id: String,
        _ text: String,
        _ start: TimeInterval,
        _ end: TimeInterval,
        _ source: TranscriptSourceLabel
    ) throws -> TimedTranscriptSpan {
        try TimedTranscriptSpan(id: id, text: text, start: start, end: end, source: source)
    }

    private func makeSentenceSpans(
        words: [String],
        start: TimeInterval,
        wordDuration: TimeInterval,
        source: TranscriptSourceLabel,
        prefix: String
    ) throws -> [TimedTranscriptSpan] {
        try words.enumerated().map { index, word in
            let spanStart = start + Double(index) * wordDuration
            return try TimedTranscriptSpan(
                id: "\(prefix)-\(index)",
                text: word,
                start: spanStart,
                end: spanStart + wordDuration,
                source: source
            )
        }
    }

    private func sorted(_ spans: [TimedTranscriptSpan]) -> [TimedTranscriptSpan] {
        spans.sorted { lhs, rhs in
            if lhs.start == rhs.start {
                return (lhs.source?.rawValue ?? "") < (rhs.source?.rawValue ?? "")
            }
            return lhs.start < rhs.start
        }
    }
}
