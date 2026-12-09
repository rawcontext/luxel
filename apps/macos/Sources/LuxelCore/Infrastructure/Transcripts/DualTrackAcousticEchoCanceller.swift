import AVFoundation
import Accelerate
import CoreMedia
import Foundation

/// Offline dual-track acoustic echo cleaner used when preparing a microphone
/// track for transcription and speaker diarization alongside a system-audio
/// reference track.
public protocol DualTrackMicrophoneEchoCleaning: Sendable {
    func prepareCleanedMicrophoneAudio(
        in audioURL: URL,
        systemTrackIndex: Int,
        microphoneTrackIndex: Int
    ) async throws -> URL?
}

public struct DualTrackAcousticEchoCanceller: DualTrackMicrophoneEchoCleaning, Sendable {
    static let processingSampleRate: Double = 16_000
    private static let maximumLagSeconds: Double = 1.2
    private static let envelopeHopSamples = 160 // 10 ms at 16 kHz
    private static let minimumEchoPeakCorrelation: Float = 0.14
    private static let minimumEchoPeakZScore: Float = 5.5
    private static let minimumWaveformCorrelation: Float = 0.08

    private let temporaryDirectory: URL

    public init(temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        self.temporaryDirectory = temporaryDirectory
    }

    public func prepareCleanedMicrophoneAudio(
        in audioURL: URL,
        systemTrackIndex: Int,
        microphoneTrackIndex: Int
    ) async throws -> URL? {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            return nil
        }

        let asset = AVURLAsset(url: audioURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard audioTracks.indices.contains(systemTrackIndex),
            audioTracks.indices.contains(microphoneTrackIndex)
        else {
            return nil
        }

        let duration = try await asset.load(.duration)
        guard duration.isValid, duration.seconds > 0.25 else {
            return nil
        }

        let systemSamples = try DualTrackEchoAudioIO.readMono16kPCM(
            from: audioTracks[systemTrackIndex],
            duration: duration,
            sampleRate: Self.processingSampleRate
        )
        let microphoneSamples = try DualTrackEchoAudioIO.readMono16kPCM(
            from: audioTracks[microphoneTrackIndex],
            duration: duration,
            sampleRate: Self.processingSampleRate
        )
        guard let cleaned = Self.cancelEchoIfDetected(
            system: systemSamples,
            microphone: microphoneSamples
        ) else {
            return nil
        }

        let outputURL = temporaryDirectory
            .appending(path: "LuxelEchoCleanedMic-\(UUID().uuidString).wav")
        try DualTrackEchoAudioIO.writeMono16kWAV(
            cleaned,
            to: outputURL,
            sampleRate: Self.processingSampleRate
        )
        return outputURL
    }

    static func cancelEchoIfDetected(
        system: [Float],
        microphone: [Float]
    ) -> [Float]? {
        let count = min(system.count, microphone.count)
        guard count >= Int(processingSampleRate * 0.5) else {
            return nil
        }

        let sys = Array(system.prefix(count))
        let mic = Array(microphone.prefix(count))
        guard let detection = detectEchoLag(system: sys, microphone: mic) else {
            return nil
        }

        let alignedReference = DualTrackEchoSignalMath.shiftSignal(sys, bySamples: detection.lagSamples)
        return SubbandAdaptiveEchoFilter.process(reference: alignedReference, microphone: mic)
    }

    // MARK: - Echo Detection & Lag Estimation

    struct EchoDetectionResult: Equatable {
        let lagSamples: Int
        let correlation: Float
        let zScore: Float
    }

    private struct EnvelopeLagPeak {
        let lagFrame: Int
        let correlation: Float
        let correlations: [Float]
    }

    static func detectEchoLag(
        system: [Float],
        microphone: [Float]
    ) -> EchoDetectionResult? {
        let sysOnset = DualTrackEchoSignalMath.onsetEnvelope(of: system, hopSamples: envelopeHopSamples)
        let micOnset = DualTrackEchoSignalMath.onsetEnvelope(of: microphone, hopSamples: envelopeHopSamples)
        let frameCount = min(sysOnset.count, micOnset.count)
        let maxLagFrames = min(
            Int((maximumLagSeconds * processingSampleRate / Double(envelopeHopSamples)).rounded()),
            frameCount / 3
        )
        guard maxLagFrames >= 4 else {
            return nil
        }

        let norm = sqrt(
            DualTrackEchoSignalMath.sumOfSquares(sysOnset, count: frameCount)
                * DualTrackEchoSignalMath.sumOfSquares(micOnset, count: frameCount)
        )
        guard norm > 1e-6 else {
            return nil
        }

        let peak = findBestEnvelopeLag(
            sysOnset: sysOnset,
            micOnset: micOnset,
            frameCount: frameCount,
            maxLagFrames: maxLagFrames,
            norm: norm
        )
        guard peak.correlation >= minimumEchoPeakCorrelation,
            let zScore = sidelobeZScore(
                correlations: peak.correlations,
                bestLagFrame: peak.lagFrame,
                maxLagFrames: maxLagFrames,
                bestCorrelation: peak.correlation
            ),
            zScore >= minimumEchoPeakZScore,
            let refinedLagSamples = refineAndVerifyWaveformLag(
                system: system,
                microphone: microphone,
                coarseLagSamples: peak.lagFrame * envelopeHopSamples
            )
        else {
            return nil
        }

        return EchoDetectionResult(
            lagSamples: refinedLagSamples,
            correlation: peak.correlation,
            zScore: zScore
        )
    }

    private static func findBestEnvelopeLag(
        sysOnset: [Float],
        micOnset: [Float],
        frameCount: Int,
        maxLagFrames: Int,
        norm: Float
    ) -> EnvelopeLagPeak {
        var correlations: [Float] = []
        correlations.reserveCapacity(maxLagFrames * 2 + 1)
        var bestLagFrame = 0
        var bestCorrelation: Float = -.greatestFiniteMagnitude

        for lag in -maxLagFrames...maxLagFrames {
            let correlation = DualTrackEchoSignalMath.laggedDotProduct(
                reference: sysOnset,
                target: micOnset,
                lag: lag,
                count: frameCount
            ) / norm
            correlations.append(correlation)
            if correlation > bestCorrelation {
                bestCorrelation = correlation
                bestLagFrame = lag
            }
        }
        return EnvelopeLagPeak(
            lagFrame: bestLagFrame,
            correlation: bestCorrelation,
            correlations: correlations
        )
    }

    private static func sidelobeZScore(
        correlations: [Float],
        bestLagFrame: Int,
        maxLagFrames: Int,
        bestCorrelation: Float
    ) -> Float? {
        let exclusionFrames = 10
        var sidelobes: [Float] = []
        sidelobes.reserveCapacity(correlations.count)
        for (index, value) in correlations.enumerated()
            where abs((index - maxLagFrames) - bestLagFrame) > exclusionFrames {
            sidelobes.append(value)
        }
        guard sidelobes.count >= 10 else {
            return nil
        }

        let mean = sidelobes.reduce(0, +) / Float(sidelobes.count)
        let variance = sidelobes.reduce(Float(0)) { partial, value in
            let delta = value - mean
            return partial + delta * delta
        } / Float(sidelobes.count)
        return (bestCorrelation - mean) / max(sqrt(variance), 1e-4)
    }

    private static func refineAndVerifyWaveformLag(
        system: [Float],
        microphone: [Float],
        coarseLagSamples: Int
    ) -> Int? {
        let count = min(system.count, microphone.count)
        let searchRadius = 240
        let analysisLength = min(count, Int(processingSampleRate * 10))
        let start = DualTrackEchoSignalMath.activeWindowStart(
            in: system,
            length: analysisLength,
            step: Int(processingSampleRate * 2)
        )
        let windowCount = min(count, start + analysisLength) - start
        guard windowCount > searchRadius * 4 else {
            return nil
        }

        var bestLag = coarseLagSamples
        var bestNormalized: Float = 0

        for offset in stride(from: -searchRadius, through: searchRadius, by: 2) {
            let lag = coarseLagSamples + offset
            let normalized = abs(
                DualTrackEchoSignalMath.normalizedWindowedCorrelation(
                    reference: system,
                    target: microphone,
                    start: start,
                    length: windowCount,
                    lag: lag
                )
            )
            if normalized > bestNormalized {
                bestNormalized = normalized
                bestLag = lag
            }
        }

        return bestNormalized >= minimumWaveformCorrelation ? bestLag : nil
    }
}
