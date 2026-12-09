import Foundation

enum CrossSourceEchoTranscriptFilter {
    static let maximumLagSearchSeconds: TimeInterval = 1.5
    static let lagBinSeconds: TimeInterval = 0.05
    static let minimumLagClusterMatches = 3
    static let alignedMatchTolerance: TimeInterval = 0.45
    static let fallbackMinLag: TimeInterval = -0.25
    static let fallbackMaxLag: TimeInterval = 0.45
    private static let maximumBridgedSpanCount = 5
    private static let maximumBridgedWordCount = 6
    private static let maximumBridgedDuration: TimeInterval = 2.5
    private static let maximumBridgeLeadingGap: TimeInterval = 1.2
    private static let maximumBridgeTrailingGap: TimeInterval = 1.8

    struct NormalizedToken {
        let word: String
        let start: TimeInterval
        let end: TimeInterval
    }

    struct LagEstimate {
        let globalLag: TimeInterval
        let samples: [(time: TimeInterval, delta: TimeInterval)]

        func localLag(around time: TimeInterval) -> TimeInterval {
            let localDeltas = samples
                .filter { abs($0.time - time) <= 25 && abs($0.delta - globalLag) <= 0.4 }
                .map(\.delta)
                .sorted()
            guard localDeltas.count >= 4 else {
                return globalLag
            }
            return localDeltas[localDeltas.count / 2]
        }
    }

    static func removingEcho(
        from sortedSpans: [TimedTranscriptSpan]
    ) -> [TimedTranscriptSpan] {
        let partitioned = partitionSpans(sortedSpans)
        guard !partitioned.systemSpans.isEmpty, !partitioned.micIndices.isEmpty else {
            return sortedSpans
        }

        let sysTokens = tokenize(spans: partitioned.systemSpans)
        let micSpans = partitioned.micIndices.map { sortedSpans[$0] }
        let micTokensBySpan = micSpans.map { tokenize(span: $0) }
        let allMicTokens = micTokensBySpan.flatMap { $0 }
        guard !sysTokens.isEmpty, !allMicTokens.isEmpty else {
            return sortedSpans
        }

        let lagEstimate = estimateEchoLag(micTokens: allMicTokens, sysTokens: sysTokens)
        var isEchoByMicSpan = classifyMicrophoneSpans(
            micSpans: micSpans,
            micTokensBySpan: micTokensBySpan,
            sysTokens: sysTokens,
            lagEstimate: lagEstimate
        )

        if let lagEstimate {
            bridgeSandwichedEchoIslands(
                micSpans: micSpans,
                micTokensBySpan: micTokensBySpan,
                systemSpans: partitioned.systemSpans,
                lagEstimate: lagEstimate,
                isEchoByMicSpan: &isEchoByMicSpan
            )
        }

        var removedIndices = Set<Int>()
        for (micIndex, isEcho) in isEchoByMicSpan.enumerated() where isEcho {
            removedIndices.insert(partitioned.micIndices[micIndex])
        }
        return sortedSpans.enumerated().compactMap { index, span in
            removedIndices.contains(index) ? nil : span
        }
    }

    private struct PartitionedSpans {
        let systemSpans: [TimedTranscriptSpan]
        let micIndices: [Int]
    }

    private static func partitionSpans(_ sortedSpans: [TimedTranscriptSpan]) -> PartitionedSpans {
        var systemSpans: [TimedTranscriptSpan] = []
        var micIndices: [Int] = []
        for (index, span) in sortedSpans.enumerated() {
            switch span.source {
            case .system:
                systemSpans.append(span)
            case .microphone:
                micIndices.append(index)
            case nil:
                break
            }
        }
        return PartitionedSpans(systemSpans: systemSpans, micIndices: micIndices)
    }

    private static func classifyMicrophoneSpans(
        micSpans: [TimedTranscriptSpan],
        micTokensBySpan: [[NormalizedToken]],
        sysTokens: [NormalizedToken],
        lagEstimate: LagEstimate?
    ) -> [Bool] {
        micTokensBySpan.enumerated().map { micIndex, tokens in
            guard !tokens.isEmpty else {
                return false
            }
            let localLag = lagEstimate?.localLag(around: micSpans[micIndex].start)
            return matchesSystemTokens(
                micTokens: tokens,
                sysTokens: sysTokens,
                confirmedLag: localLag
            )
        }
    }

    // MARK: - Lag Estimation

    private static func estimateEchoLag(
        micTokens: [NormalizedToken],
        sysTokens: [NormalizedToken]
    ) -> LagEstimate? {
        let samples = collectLagSamples(micTokens: micTokens, sysTokens: sysTokens)
        guard samples.count >= minimumLagClusterMatches,
            let peakCenter = dominantLagPeak(from: samples)
        else {
            return nil
        }

        let inliers = samples
            .map(\.delta)
            .filter { abs($0 - peakCenter) <= 0.18 }
            .sorted()
        guard inliers.count >= minimumLagClusterMatches else {
            return nil
        }
        return LagEstimate(globalLag: inliers[inliers.count / 2], samples: samples)
    }

    private static func collectLagSamples(
        micTokens: [NormalizedToken],
        sysTokens: [NormalizedToken]
    ) -> [(time: TimeInterval, delta: TimeInterval)] {
        var sysByWord: [String: [NormalizedToken]] = [:]
        for token in sysTokens {
            sysByWord[token.word, default: []].append(token)
        }

        var samples: [(time: TimeInterval, delta: TimeInterval)] = []
        for mic in micTokens {
            guard let candidates = sysByWord[mic.word],
                let bestDelta = nearestDelta(for: mic, in: candidates)
            else {
                continue
            }
            samples.append((mic.start, bestDelta))
        }
        return samples
    }

    private static func nearestDelta(
        for mic: NormalizedToken,
        in candidates: [NormalizedToken]
    ) -> TimeInterval? {
        var bestDelta: TimeInterval?
        var bestAbs = maximumLagSearchSeconds + 1
        for sys in candidates {
            let delta = mic.start - sys.start
            if abs(delta) <= maximumLagSearchSeconds, abs(delta) < bestAbs {
                bestAbs = abs(delta)
                bestDelta = delta
            }
        }
        return bestDelta
    }

    private static func dominantLagPeak(
        from samples: [(time: TimeInterval, delta: TimeInterval)]
    ) -> TimeInterval? {
        let binCount = Int((maximumLagSearchSeconds * 2 / lagBinSeconds).rounded()) + 1
        var histogram = [Int](repeating: 0, count: binCount)
        for sample in samples {
            let rawBin = Int(((sample.delta + maximumLagSearchSeconds) / lagBinSeconds).rounded())
            histogram[max(0, min(binCount - 1, rawBin))] += 1
        }

        var bestCenterBin = 0
        var bestWindowCount = 0
        for bin in 0..<binCount {
            let low = max(0, bin - 1)
            let high = min(binCount - 1, bin + 1)
            let windowSum = histogram[low...high].reduce(0, +)
            if windowSum > bestWindowCount {
                bestWindowCount = windowSum
                bestCenterBin = bin
            }
        }

        guard bestWindowCount >= minimumLagClusterMatches else {
            return nil
        }
        return Double(bestCenterBin) * lagBinSeconds - maximumLagSearchSeconds
    }

    // MARK: - Sandwiched Echo-Island Bridging

    private static func bridgeSandwichedEchoIslands(
        micSpans: [TimedTranscriptSpan],
        micTokensBySpan: [[NormalizedToken]],
        systemSpans: [TimedTranscriptSpan],
        lagEstimate: LagEstimate,
        isEchoByMicSpan: inout [Bool]
    ) {
        var index = 0
        while index < micSpans.count {
            guard !isEchoByMicSpan[index] else {
                index += 1
                continue
            }

            var runEnd = index
            while runEnd + 1 < micSpans.count, !isEchoByMicSpan[runEnd + 1] {
                runEnd += 1
            }
            defer { index = runEnd + 1 }

            guard index > 0,
                runEnd + 1 < micSpans.count,
                isEchoByMicSpan[index - 1],
                isEchoByMicSpan[runEnd + 1]
            else {
                continue
            }

            let wordCount = (index...runEnd).reduce(0) { $0 + micTokensBySpan[$1].count }
            let runStart = micSpans[index].start
            let runFinish = micSpans[runEnd].end
            guard runEnd - index + 1 <= maximumBridgedSpanCount,
                wordCount <= maximumBridgedWordCount,
                runFinish - runStart <= maximumBridgedDuration,
                runStart - micSpans[index - 1].end <= maximumBridgeLeadingGap,
                micSpans[runEnd + 1].start - runFinish <= maximumBridgeTrailingGap
            else {
                continue
            }

            let localLag = lagEstimate.localLag(around: runStart)
            let alignedStart = runStart - localLag - 0.35
            let alignedEnd = runFinish - localLag + 0.35
            if systemSpans.contains(where: { $0.end >= alignedStart && $0.start <= alignedEnd }) {
                for mark in index...runEnd {
                    isEchoByMicSpan[mark] = true
                }
            }
        }
    }
}
